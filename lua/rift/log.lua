-- The commit graph (:RiftLog): your branch drawn from its merge base with
-- trunk, a preview of the commit under the cursor, and one key to edit any
-- commit on it. Opens in its own tab; diffs open on top and `q` comes back.
local api = vim.api
local config = require("rift.config")
local util = require("rift.util")
local panel = require("rift.panel")
local icons = require("rift.icons")
local ops = require("rift.ops")

local Log = {}
Log.__index = Log

local M = {}
local logs = {} ---@type table<integer, table> tabpage -> log
local ns = api.nvim_create_namespace("rift_log")
M.ns = ns

function M.get(tab)
  tab = tab or api.nvim_get_current_tabpage()
  local l = logs[tab]
  if l and l:valid() then
    return l
  end
end

function M.all()
  local out = {}
  for _, l in pairs(logs) do
    if l:valid() then
      out[#out + 1] = l
    end
  end
  return out
end

-- Actions ------------------------------------------------------------------------

local function cur()
  return M.get()
end

M.actions = {
  open = { "open the commit's diff", function(l) l:open_diff() end },
  edit = { "edit this commit", function(l) l:edit() end },
  new = { util.by_kind(nil, "new change on top (a branch off it)"), function(l) l:new_change() end },
  insert = { util.by_kind(nil, "new change after it, inside the chain (what's above moves on top)"), function(l) l:with(function(c) ops.insert_after(l.adapter, c) end) end },
  finish = { "finish the edit", function(l) ops.finish(l.adapter) end },
  abort = { "abort the edit", function(l) ops.abort(l.adapter) end },
  undo = { util.by_kind("undo the last operation (branch reflog)", "undo the last jj operation (any, not just rift's)"), function(l) ops.undo(l.adapter) end },
  describe = { util.by_kind("reword this commit", "describe this commit"), function(l) l:with(function(c) require("rift.rewrite").reword(l.adapter, c, l.win) end) end },
  squash = { "squash into its parent, keeping the parent's message", function(l) l:with(function(c) require("rift.rewrite").squash(l.adapter, c) end) end },
  drop = { util.by_kind("drop this commit", "abandon this commit"), function(l) l:with(function(c) require("rift.rewrite").drop(l.adapter, c) end) end },
  rebase = { "rebase this and what's above it onto…", function(l) l:with(function(c) require("rift.rewrite").rebase(l.adapter, c) end) end },
  pick_into = { util.by_kind("cherry-pick a commit onto HEAD: its hash or a branch (p on HEAD)", "pick commits in right after this one: a hash (fetched if missing), a bookmark (its whole branch) or a revset"), function(l) l:with(function(c) require("rift.rewrite").pick_into(l.adapter, c) end) end },
  cherry_pick = { util.by_kind("cherry-pick it onto HEAD (or the selected commits)", "cherry-pick it under @ (or the selected changes)"), function(l) l:with(function(c) require("rift.rewrite").cherry_pick(l.adapter, c) end) end },
  bookmark = { util.by_kind("new branch here", "set a bookmark here"), function(l) l:with(function(c) require("rift.rewrite").bookmark(l.adapter, c) end) end },
  split = { util.by_kind(nil, "split this change: edit it, then S in status"), function(l) l:with(function(c) require("rift.rewrite").split(l.adapter, c) end) end },
  plan = { "reorder plan: reorder, drop and fold commits at once", function(l) require("rift.plan").open(l) end },
  resolve = { util.by_kind("resolve the conflicts in the status view", "resolve this commit's conflicts in a new change on top"), function(l) l:resolve() end },
  status = { "status view", function(l) require("rift.screen").go("status", l.adapter) end },
  branches = { "branches and remotes", function(l) require("rift.screen").go("branches", l.adapter) end },
  shelf = { util.shelf_name, function(l) require("rift.screen").go("shelf", l.adapter) end },
  fetch = { util.by_kind("fetch and pull menu", "fetch menu"), function(l) require("rift.remote").fetch_menu(l.adapter) end },
  menu = { "all actions for this commit", function(l) l:menu() end },
  widen = { "this branch ⇄ all history", function(l) l:widen() end },
  revs = { "show another revset or range", function(l) l:ask_revs() end },
  copy = { "copy the commit id", function(l) l:copy() end },
  next = { "next commit", function(l) l:jump(1) end },
  prev = { "previous commit", function(l) l:jump(-1) end },
  refresh = { "refresh", function(l) l:refresh() end },
  close = { "close the log", function(l) l:close() end },
  help = { "this help", function(l) l:help() end },
}

-- Actions that also work on a visual selection of commits.
local VISUAL = {
  cherry_pick = function(l, cs)
    if #cs == 0 then
      return util.notify("no commits selected")
    end
    require("rift.rewrite").cherry_pick(l.adapter, cs)
  end,
}

local HELP_GROUPS = {
  { "Commits", { "open", "edit", "new", "insert", "menu", "copy", "next", "prev" } },
  { "Rewriting", { "describe", "squash", "drop", "rebase", "cherry_pick", "pick_into", "split", "plan", "bookmark" } },
  { "Editing", { "finish", "abort", "resolve", "undo" } },
  { "View", { "widen", "revs", "fetch", "status", "branches", "shelf", "refresh", "close", "help" } },
}

function M.run(name)
  local l = cur()
  local a = M.actions[name]
  if not (l and a) then
    return util.warn(l and ("unknown log action " .. tostring(name)) or "not in a rift log")
  end
  a[2](l)
end

-- Layout ---------------------------------------------------------------------------

local function scratch(name, ft)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = ft
  pcall(api.nvim_buf_set_name, buf, name)
  return buf
end

local function set_wo(win, opts)
  for k, v in pairs(opts) do
    pcall(api.nvim_set_option_value, k, v, { win = win, scope = "local" })
  end
end

local WIN_OPTS = {
  number = false,
  relativenumber = false,
  signcolumn = "no",
  foldcolumn = "0",
  statuscolumn = "",
  wrap = false,
  spell = false,
  list = false,
  winhighlight = "Normal:RiftNormal,EndOfBuffer:RiftNormal,WinBar:RiftNormal,WinBarNC:RiftNormal",
}

function Log.new(adapter, opts)
  opts = opts or {}
  return setmetatable({ adapter = adapter, revs = opts.revs, all = false, gen = 0, rows = {}, cache = {}, line_map = {} }, Log)
end

function Log:valid()
  return not self.cleaned
    and self.tab ~= nil
    and api.nvim_tabpage_is_valid(self.tab)
    and self.win ~= nil
    and api.nvim_win_is_valid(self.win)
end

function Log:create_layout()
  self.prev_tab = api.nvim_get_current_tabpage()
  vim.cmd("tabnew")
  self.tab = api.nvim_get_current_tabpage()
  local initial = api.nvim_get_current_buf()
  self.win = api.nvim_get_current_win()
  self.buf = scratch("rift://log/" .. self.tab, "riftlog")
  self.pbuf = scratch("rift://log/" .. self.tab .. "/commit", "riftcommit")
  api.nvim_win_set_buf(self.win, self.buf)
  if api.nvim_buf_is_valid(initial) and api.nvim_buf_get_name(initial) == "" and not vim.bo[initial].modified then
    pcall(api.nvim_buf_delete, initial, { force = true })
  end
  vim.cmd("rightbelow vsplit")
  self.pwin = api.nvim_get_current_win()
  api.nvim_win_set_buf(self.pwin, self.pbuf)
  set_wo(self.win, vim.tbl_extend("force", WIN_OPTS, { cursorline = true }))
  set_wo(self.pwin, vim.tbl_extend("force", WIN_OPTS, { cursorline = false, winfixwidth = true }))
  api.nvim_win_set_width(self.pwin, math.max(40, math.floor(vim.o.columns * 0.42)))
  api.nvim_set_current_win(self.win)
  vim.t[self.tab].rift = true
  logs[self.tab] = self
  self:install_keys()
  self:install_autocmds()
  local hintbar = require("rift.hintbar")
  hintbar.attach(self.tab, function()
    return hintbar.format(self:hint_keys())
  end)
end

--- The hint bar's keys, ? first so a narrow bar keeps it.
function Log:hint_keys()
  local info = self.info or {}
  local jj = self.adapter.kind == "jj"
  local list = { { "?", "keys" }, { "⏎", "diff" }, { "e", "edit" } }
  if self.state then
    vim.list_extend(list, { { "C", "finish" }, { "A", "abort" } })
  end
  if jj then
    vim.list_extend(list, { { "n", "new on it" }, { "N", "insert after" } })
  end
  vim.list_extend(list, { { "d", "describe" }, { "s", "squash" }, { "r", "rebase" }, { "c", "cherry-pick" }, { "p", "pick in" }, { "b", jj and "bookmark" or "branch" }, { ".", "more" }, { "W", info.all and "this branch" or "all history" } })
  return list
end

function Log:install_keys()
  for lhs, action in pairs(config.options.keymaps.log or {}) do
    if action then
      vim.keymap.set("n", lhs, function()
        M.run(action)
      end, { buffer = self.buf, nowait = true, silent = true, desc = "rift log: " .. action })
      if VISUAL[action] then
        vim.keymap.set("x", lhs, function()
          local from, to = vim.fn.line("v"), vim.fn.line(".")
          api.nvim_feedkeys(api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
          VISUAL[action](self, self:commits_between(math.min(from, to), math.max(from, to)))
        end, { buffer = self.buf, nowait = true, silent = true, desc = "rift log: " .. action .. " the selected commits" })
      end
    end
  end
  -- The commit pane: <CR> on a file opens the diff there.
  local pmaps = {
    ["<CR>"] = function()
      self:open_preview_file()
    end,
    ["q"] = function()
      self:close()
    end,
    ["?"] = function()
      self:help()
    end,
  }
  for lhs, fn in pairs(pmaps) do
    vim.keymap.set("n", lhs, fn, { buffer = self.pbuf, nowait = true, silent = true })
  end
end

function Log:install_autocmds()
  self.augroup = api.nvim_create_augroup("rift_log_" .. self.tab, { clear = true })
  local preview = util.debounce(40, function()
    if self:valid() then
      self:preview_at_cursor()
    end
  end)
  api.nvim_create_autocmd("CursorMoved", {
    group = self.augroup,
    buffer = self.buf,
    callback = function()
      preview()
    end,
  })
  -- Coming back from a diff tab (or from anywhere): pick up new commits.
  api.nvim_create_autocmd("TabEnter", {
    group = self.augroup,
    callback = function()
      if api.nvim_get_current_tabpage() == self.tab and self:valid() then
        self:refresh()
      end
    end,
  })
  api.nvim_create_autocmd("WinClosed", {
    group = self.augroup,
    callback = function(ev)
      local win = tonumber(ev.match)
      if (win == self.win or win == self.pwin) and not self.closing then
        vim.schedule(function()
          self:close()
        end)
      end
    end,
  })
end

-- Data ----------------------------------------------------------------------------------

--- Rows that are commits, newest first.
function Log:commits()
  local out = {}
  for _, r in ipairs(self.rows) do
    if r.commit then
      out[#out + 1] = r.commit
    end
  end
  return out
end

local function key(a, c)
  return a.kind == "jj" and c.short or c.id
end

function Log:commit_at(lnum)
  lnum = lnum or api.nvim_win_get_cursor(self.win)[1]
  -- Connector lines belong to the commit above them.
  for l = lnum, 1, -1 do
    local item = self.line_map[l]
    if item and item.kind == "commit" then
      return self.rows[item.idx].commit, l
    end
  end
  for l = lnum + 1, #self.line_map do
    local item = self.line_map[l]
    if item and item.kind == "commit" then
      return self.rows[item.idx].commit, l
    end
  end
end

--- The commits drawn on lines `from`..`to`, newest first (graph order).
function Log:commits_between(from, to)
  local out, seen = {}, {}
  for l = from, to do
    local item = self.line_map[l]
    if item and item.kind == "commit" and not seen[item.idx] then
      seen[item.idx] = true
      out[#out + 1] = self.rows[item.idx].commit
    end
  end
  return out
end

function Log:line_of(k)
  for l, item in pairs(self.line_map) do
    if item and item.kind == "commit" and key(self.adapter, self.rows[item.idx].commit) == k then
      return l
    end
  end
end

---@param opts? { focus_head?: boolean }
function Log:refresh(opts)
  opts = opts or {}
  if not self:valid() then
    return
  end
  self.gen = self.gen + 1
  local gen = self.gen
  local keep = not opts.focus_head and self.rows and #self.rows > 0 and self:commit_at()
  local keep_key = keep and key(self.adapter, keep)
  util.spawn(function()
    local a = self.adapter
    -- jj snapshots in the graph call itself (one jj call fewer); with a revset of the
    -- user's own, snapshot first so @ in it means the current working copy.
    local together = a.kind == "jj" and not self.revs
    if not together then
      local ok, err = a:snapshot()
      if not ok then
        self.error = err
        return self:render()
      end
    end
    local rows, info = a:graph({ all = self.all, revs = self.revs, snapshot = together })
    local state = ops.state(a)
    local branch = a.kind == "git" and a:current_name() or nil
    if gen ~= self.gen or not self:valid() then
      return
    end
    self.rows, self.info, self.state, self.branch = rows, info or {}, state, branch
    self.error = self.info.error
    self.loaded = true
    self:render()
    local line = keep_key and self:line_of(keep_key)
    if not line then
      for l, item in pairs(self.line_map) do
        if item and item.kind == "commit" and self.rows[item.idx].commit.head then
          line = l
        end
      end
    end
    line = line or self:first_commit_line()
    if line then
      pcall(api.nvim_win_set_cursor, self.win, { line, 0 })
    end
    if a.previews then
      self:prefetch(gen)
    end
    self:preview_at_cursor()
  end)
end

--- Load the previews of your own commits on the graph in one call, so moving
--- through them shows each at once (a call per commit costs in big repos). The
--- commit under the cursor shows as loading meanwhile.
local PREFETCH_MAX = 100

function Log:prefetch(gen)
  local want = {}
  for _, row in ipairs(self.rows or {}) do
    local c = row.commit
    if c and not c.immutable and not self.cache[c.id] and #want < PREFETCH_MAX then
      want[#want + 1] = c.id
    end
  end
  if #want == 0 then
    return
  end
  local c = self:commit_at()
  if c and not self.cache[c.id] then
    self.previewing = c.id
    self:render_preview(c)
  end
  local pending = {}
  for _, id in ipairs(want) do
    pending[id] = true
  end
  self.prefetching = pending
  local got = self.adapter:previews(want)
  if self.prefetching == pending then
    self.prefetching = nil
  end
  if gen ~= self.gen or not self:valid() then
    return
  end
  for id, entry in pairs(got) do
    self.cache[id] = entry
  end
  self.previewing = nil
end

function Log:first_commit_line()
  for l = 1, #self.line_map do
    local item = self.line_map[l]
    if item and item.kind == "commit" then
      return l
    end
  end
end

-- Rendering ---------------------------------------------------------------------------------

local CHAR = "[%z\1-\127\194-\244][\128-\191]*"
local NODE_HL = {
  ["@"] = "RiftGraphHead",
  ["●"] = "RiftGraphNode",
  ["○"] = "RiftGraphNode",
  ["◉"] = "RiftGraphNode",
  ["◆"] = "RiftGraphTrunk",
  ["×"] = "RiftStatusX",
  ["~"] = "RiftDim",
}

local function graph_chunks(g, c)
  local chunks = {}
  for ch in g:gmatch(CHAR) do
    local hl = NODE_HL[ch] or "RiftGraph"
    if c and c.base and NODE_HL[ch] and ch ~= "@" then
      hl = "RiftGraphTrunk"
    end
    local last = chunks[#chunks]
    if last and last[2] == hl then
      last[1] = last[1] .. ch
    else
      chunks[#chunks + 1] = { ch, hl }
    end
  end
  return chunks
end

local function labels(chunks, c)
  for name in (c.bookmarks or ""):gmatch("%S+") do
    vim.list_extend(chunks, { { "  " }, { name, "RiftTag" } })
  end
  for name in (c.remotes or ""):gmatch("%S+") do
    vim.list_extend(chunks, { { " " }, { name, "RiftTagRemote" } })
  end
  for name in (c.tags or ""):gmatch("%S+") do
    vim.list_extend(chunks, { { " " }, { "◆ " .. name, "RiftTagTag" } })
  end
end

function Log:scope_line(b)
  local info, a = self.info or {}, self.adapter
  local n = 0
  for _, r in ipairs(self.rows) do
    if r.commit and not r.commit.base and not (a.kind == "jj" and r.commit.wc and r.commit.empty) then
      n = n + 1
    end
  end
  local name = self.branch
  if a.kind == "jj" then
    -- The nearest bookmark at or below @.
    for _, r in ipairs(self.rows) do
      if r.commit and r.commit.bookmarks then
        name = r.commit.bookmarks:match("%S+")
        break
      end
    end
  end
  if not name or name == "HEAD" then
    name = a.kind == "jj" and "@" or "HEAD"
  end
  local line = { { " " }, { "⎇ ", "RiftKey" }, { name, "RiftRev" } }
  if info.revs then
    vim.list_extend(line, { { "  " }, { (a.kind == "jj" and "revset " or "range ") .. info.revs, "RiftDim" } })
  elseif info.base then
    local what = n == 1 and " commit" or " commits"
    vim.list_extend(line, { { "  " }, { n .. what .. " since ", "RiftDim" }, { info.trunk, "RiftRev" } })
  elseif info.all then
    vim.list_extend(line, { { "  " }, { "all history", "RiftDim" } })
  elseif info.fallback then
    vim.list_extend(line, { { "  " }, { ("no trunk found · last %d commits"):format(config.options.scope_fallback), "RiftDim" } })
  end
  b:add(line)
end

function Log:banner(b)
  local st = self.state
  if not st then
    return
  end
  local t = st.target or {}
  local what = { { t.short or "", "RiftHash" }, { " " .. (t.subject or ""), "RiftFile" } }
  if st.conflicts and st.conflicts > 0 then
    local line = { { " " }, { "✕ ", "RiftStatusX" }, { "rebase stopped on ", "RiftStrong" } }
    vim.list_extend(line, what)
    b:add(line)
    b:add({
      { " " },
      { ("%d conflicted %s · "):format(st.conflicts, st.conflicts == 1 and "file" or "files"), "RiftDim" },
      { "C", "RiftKey" },
      { " continue once resolved  ", "RiftDim" },
      { "A", "RiftKey" },
      { " abort", "RiftDim" },
    })
  elseif st.editing then
    local line = { { " " }, { "✎ ", "RiftAccent" }, { "editing ", "RiftStrong" } }
    vim.list_extend(line, what)
    b:add(line)
    if self.adapter.kind == "jj" then
      b:add({
        { " " },
        { "C", "RiftKey" },
        { " done, back to " .. (st.back or "where you were") .. "  ", "RiftDim" },
        { "A", "RiftKey" },
        { " undo the edit", "RiftDim" },
      })
    else
      b:add({
        { " " },
        { "C", "RiftKey" },
        { " amend your changes and finish  ", "RiftDim" },
        { "A", "RiftKey" },
        { " abort", "RiftDim" },
      })
    end
  else
    b:add({ { " " }, { "⟳ ", "RiftAccent" }, { "rebase in progress  ", "RiftStrong" }, { "C", "RiftKey" }, { " continue  ", "RiftDim" }, { "A", "RiftKey" }, { " abort", "RiftDim" } })
  end
end

function Log:render()
  if not (self.buf and api.nvim_buf_is_valid(self.buf)) then
    return
  end
  local a = self.adapter
  local b = panel.builder()
  require("rift.screen").tabs(b, "log", a)
  b:blank()
  self:scope_line(b)
  self:banner(b)
  b:blank()
  if self.error then
    b:add({ { " " }, { self.error, "DiagnosticError" } })
  elseif not self.loaded then
    b:add({ { " " }, { "Loading…", "RiftDim" } })
  elseif #self.rows == 0 then
    b:add({ { " " }, { "No commits", "RiftDim" } })
  end
  local editing = self.state and self.state.target and self.state.target.short
  local width = api.nvim_win_is_valid(self.win) and api.nvim_win_get_width(self.win) or 80
  -- Shorten a long subject (to 30 columns at most) so the row and its date
  -- fit; when that isn't enough, drop the date rather than the subject.
  local function fit(chunks, si, date)
    local used = 0
    for _, ch in ipairs(chunks) do
      used = used + vim.fn.strdisplaywidth(ch[1])
    end
    local function cut(over, min)
      if over <= 0 or not si then
        return over
      end
      local sub = chunks[si][1]
      local n = vim.fn.strchars(sub)
      local keep = math.max(min, n - over - 1)
      if keep < n then
        chunks[si][1] = vim.fn.strcharpart(sub, 0, keep) .. "…"
        return over - (n - keep - 1)
      end
      return over
    end
    if date then
      local orig = si and chunks[si][1]
      if cut(used + vim.fn.strdisplaywidth(date) + 3 - width, 30) <= 0 then
        return date
      end
      if si then
        chunks[si][1] = orig
      end
    end
    cut(used + 1 - width, 12)
    return nil
  end
  for i, row in ipairs(self.rows) do
    local c = row.commit
    local chunks = { { " " } }
    vim.list_extend(chunks, graph_chunks(row.graph, c))
    if c then
      chunks[#chunks + 1] = { " " }
      chunks[#chunks + 1] = { c.short, c.base and "RiftDim" or "RiftHash" }
      chunks[#chunks + 1] = { " " }
      local si
      if c.subject then
        chunks[#chunks + 1] = { c.subject, c.head and "RiftStrong" or "RiftFile" }
        si = #chunks
      else
        chunks[#chunks + 1] = { c.empty and "(empty)" or "(no description)", "RiftDim" }
      end
      labels(chunks, c)
      if c.conflict then
        vim.list_extend(chunks, { { "  " }, { "conflict", "RiftStatusX" } })
      end
      if editing and (c.short == editing or vim.startswith(c.id, editing)) then
        vim.list_extend(chunks, { { "  " }, { "✎ editing", "RiftAccent" } })
      end
      if c.base then
        vim.list_extend(chunks, { { "  " }, { "merge base", "RiftBase" } })
      end
      local date = fit(chunks, si, c.date ~= "" and c.date or nil)
      b:add(chunks, { kind = "commit", idx = i }, { right = date and { { date .. " ", "RiftDim" } } or nil })
    else
      b:add(chunks)
    end
  end
  panel.write(self.buf, b, ns)
  self.line_map = b.map
  self:set_winbar()
end

function Log:set_winbar()
  if not api.nvim_win_is_valid(self.win) then
    return
  end
  local function k(lhs, text)
    return "%#RiftKey#" .. lhs .. "%#RiftDim# " .. text
  end
  local info = self.info or {}
  local scope = info.revs and util.sl_escape(info.revs) or info.base and ("since " .. util.sl_escape(info.trunk)) or info.all and "all history" or ""
  -- The scope stays up here; the keys are in the hint bar at the bottom.
  vim.wo[self.win].winbar = "%#RiftWinbarRev# log%#RiftWinbarSep# │ %#RiftWinbarPath#" .. scope
  require("rift.hintbar").update(self.tab)
end

-- Preview -------------------------------------------------------------------------------------

function Log:preview_at_cursor()
  if not self:valid() then
    return
  end
  local c = self:commit_at()
  if not c then
    self.previewing = nil
    return self:render_preview(nil)
  end
  if self.previewing == c.id and self.cache[c.id] then
    return
  end
  self.previewing = c.id
  self:render_preview(c)
  if self.cache[c.id] or (self.prefetching and self.prefetching[c.id]) then
    return -- cached, or on its way with the others
  end
  util.spawn(function()
    local a = self.adapter
    local entry = { files = nil }
    local parent = c.parents and c.parents[1]
    if not parent then
      parent = a.kind == "git" and a:empty_tree() or nil
    end
    local res = util.all({
      function()
        return a:message(c.id)
      end,
      function()
        if not parent then
          return {}
        end
        if a.changed_files_stats then
          -- jj: the files and their counts in one call.
          local files, _, wait_stats = a:changed_files_stats(parent, c.id)
          return { files = files or {}, stats = wait_stats() }
        end
        return a:changed_files(parent, c.id) or {}
      end,
    })
    local got = res[2] or {}
    entry.message, entry.files, entry.parent = res[1] or "", got.files or got, parent
    if (got.stats or a.stats) and parent and #entry.files > 0 then
      local stats = got.stats or a:stats(parent, c.id)
      for _, f in ipairs(entry.files) do
        local s = stats[f.path]
        if s then
          f.added, f.removed, f.binary = s.added, s.removed, s.binary
        end
      end
    end
    self.cache[c.id] = entry
    if self.previewing == c.id and self:valid() then
      self:render_preview(c)
    end
  end)
end

function Log:render_preview(c)
  if not (self.pbuf and api.nvim_buf_is_valid(self.pbuf)) then
    return
  end
  local a = self.adapter
  local b = panel.builder()
  if not c then
    panel.write(self.pbuf, b, ns)
    return
  end
  local entry = self.cache[c.id]
  local head = { { " " }, { c.short, "RiftHash" } }
  if a.kind == "jj" then
    vim.list_extend(head, { { "  " }, { c.id:sub(1, 12), "RiftDim" } })
  end
  if c.base then
    vim.list_extend(head, { { "  " }, { "merge base with " .. (self.info.trunk or "trunk"), "RiftBase" } })
  end
  b:add(head)
  b:add({ { " " }, { (c.author or "") .. " · " .. (c.date or ""), "RiftDim" } })
  local refs = {}
  labels(refs, c)
  if #refs > 0 then
    refs[1] = { " " }
    b:add(refs)
  end
  b:blank()
  if not entry then
    b:add({ { " " }, { c.subject or "(no description)", "RiftStrong" } })
    b:blank()
    b:add({ { " " }, { "Loading…", "RiftDim" } })
    panel.write(self.pbuf, b, ns)
    return
  end
  local msg = util.lines(entry.message)
  if #msg == 0 then
    b:add({ { " " }, { "(no description)", "RiftDim" } })
  end
  for i, l in ipairs(msg) do
    b:add({ { " " }, { l, i == 1 and "RiftStrong" or "RiftFile" } })
  end
  b:blank()
  local add, rem = 0, 0
  for _, f in ipairs(entry.files) do
    add, rem = add + (f.added or 0), rem + (f.removed or 0)
  end
  local n = #entry.files
  local sum = { { " " }, { n == 0 and "no changes" or (n .. (n == 1 and " file" or " files")), "RiftDim" } }
  if add > 0 then
    vim.list_extend(sum, { { "  " }, { "+" .. add, "RiftAdded" } })
  end
  if rem > 0 then
    vim.list_extend(sum, { { " " }, { "−" .. rem, "RiftRemoved" } })
  end
  b:add(sum)
  local files = vim.deepcopy(entry.files)
  table.sort(files, function(x, y)
    return x.path < y.path
  end)
  for _, f in ipairs(files) do
    local chunks = { { " " }, { f.status, panel.STATUS_HL[f.status] or "RiftStatusM" }, { " " } }
    local icon, icon_hl = icons.file(f.path)
    if icon ~= "" then
      vim.list_extend(chunks, { { icon, icon_hl }, { " " } })
    end
    local dir = util.dirname(f.path)
    if dir ~= "" then
      chunks[#chunks + 1] = { dir .. "/", "RiftDim" }
    end
    chunks[#chunks + 1] = { util.basename(f.path), "RiftFile" }
    if f.old_path then
      chunks[#chunks + 1] = { " ← " .. f.old_path, "RiftDim" }
    end
    b:add(chunks, { kind = "file", path = f.path }, { right = panel.counts(f) })
  end
  panel.write(self.pbuf, b, ns)
  self.preview_map = b.map
  if api.nvim_win_is_valid(self.pwin) then
    vim.wo[self.pwin].winbar = "%#RiftWinbarRev# "
      .. util.sl_escape(c.short)
      .. "%#RiftWinbarSep# │ %#RiftWinbarPath#"
      .. util.sl_escape(c.subject or "(no description)")
  end
end

-- Actions -------------------------------------------------------------------------------------

function Log:selected()
  local c = self:commit_at()
  if not c then
    util.notify("no commit here")
  end
  return c
end

--- Open the diff of commit `c` (default: under the cursor), stepping through
--- this graph's commits with ]r / [r.
function Log:open_diff(c, path)
  c = c or self:selected()
  if not c then
    return
  end
  local a = self.adapter
  local rift = require("rift")
  if a.kind == "jj" and c.wc then
    return rift.open({ kind = "working" }, { adapter = a, path = path })
  end
  local list, idx = {}, nil
  for _, x in ipairs(self:commits()) do
    if not (a.kind == "jj" and x.wc) then
      list[#list + 1] = x
      if x.id == c.id then
        idx = #list
      end
    end
  end
  return rift.open_commit(list, idx or 1, { adapter = a, path = path })
end

function Log:open_preview_file()
  local lnum = api.nvim_win_get_cursor(self.pwin)[1]
  local item = self.preview_map and self.preview_map[lnum]
  local c = self.previewing and self:commit_by_id(self.previewing)
  if c then
    self:open_diff(c, item and item.kind == "file" and item.path or nil)
  end
end

function Log:commit_by_id(id)
  for _, c in ipairs(self:commits()) do
    if c.id == id then
      return c
    end
  end
end

--- Run fn with the commit under the cursor.
function Log:with(fn)
  local c = self:selected()
  if c then
    fn(c)
  end
end

function Log:edit()
  local c = self:selected()
  if not c then
    return
  end
  if c.base and self.adapter.kind == "git" then
    return util.warn(("%s is the merge base, on %s: edit the commits above it"):format(c.short, self.info.trunk or "trunk"))
  end
  ops.edit(self.adapter, c)
end

function Log:new_change()
  local c = self:selected()
  if c then
    ops.new(self.adapter, c)
  end
end

--- X: resolve the conflicts of the commit under the cursor. jj: if it isn't @,
--- start a new change on top of it (jj materializes the conflict there), then
--- open the status view on it; s squashes the fix back in.
function Log:resolve()
  local c = self:selected()
  if not c then
    return
  end
  local a = self.adapter
  if a.kind ~= "jj" then
    return require("rift.screen").go("status", a)
  end
  if not c.conflict then
    return util.notify(c.short .. " has no conflicts")
  end
  util.spawn(function()
    if not c.wc then
      local res = a:run({ "new", c.id }, true)
      if res.code ~= 0 then
        return util.warn("couldn't start a change on " .. c.short .. ": " .. util.first_line(res.stderr))
      end
      util.notify(("resolving %s in a new change on top · fix the files, then s squashes the fix into it"):format(c.short))
    end
    ops.refresh_all()
    vim.schedule(function()
      require("rift.screen").go("status", a)
    end)
  end)
end

function Log:copy()
  local c = self:selected()
  if not c then
    return
  end
  local id = self.adapter.kind == "jj" and c.short or c.id
  vim.fn.setreg('"', id)
  pcall(vim.fn.setreg, "+", id)
  util.notify("copied " .. id)
end

function Log:jump(dir)
  local _, line = self:commit_at()
  if not line then
    return
  end
  local l = line + dir
  while l >= 1 and l <= #self.line_map do
    local item = self.line_map[l]
    if item and item.kind == "commit" then
      return api.nvim_win_set_cursor(self.win, { l, 0 })
    end
    l = l + dir
  end
end

function Log:widen()
  if self.revs then
    self.revs = nil
  else
    self.all = not self.all
  end
  self:refresh()
end

function Log:ask_revs()
  local prompt = self.adapter.kind == "jj" and "Rift log revset (empty: this branch): " or "Rift log range (empty: this branch): "
  vim.ui.input({ prompt = prompt, default = self.revs }, function(input)
    if input == nil then
      return
    end
    input = vim.trim(input)
    self.revs = input ~= "" and input or nil
    self.all = false
    self:refresh({ focus_head = true })
  end)
end

function Log:menu()
  local c = self:selected()
  if not c then
    return
  end
  local a = self.adapter
  local items = {}
  local function add(lhs, text, fn)
    items[#items + 1] = { chunks = { { string.format("%-5s", lhs), "RiftKey" }, { text, "RiftFile" } }, run = fn }
  end
  add("⏎", "open its diff", function()
    self:open_diff(c)
  end)
  add("e", a.kind == "jj" and "edit it (make it @)" or "edit it (stop a rebase there)", function()
    self:edit()
  end)
  if a.kind == "jj" then
    add("n", "new change on top (a branch off it)", function()
      ops.new(a, c)
    end)
    add("N", "new change after it, inside the chain", function()
      ops.insert_after(a, c)
    end)
    if c.conflict then
      add("X", "resolve its conflicts", function()
        self:resolve()
      end)
    end
  end
  if self.state then
    add("C", "finish the edit", function()
      ops.finish(a)
    end)
    add("A", "abort the edit", function()
      ops.abort(a)
    end)
  end
  local rw = require("rift.rewrite")
  add("d w", a.kind == "jj" and "describe it" or "reword it", function()
    rw.reword(a, c, self.win)
  end)
  if not c.base then
    add("s", "squash it into its parent", function()
      rw.squash(a, c)
    end)
    add("x", a.kind == "jj" and "abandon it" or "drop it", function()
      rw.drop(a, c)
    end)
  end
  add("r", "rebase " .. (a.kind == "jj" and "it and its descendants" or (c.base and "the branch" or "it and the commits above")) .. " onto…", function()
    rw.rebase(a, c)
  end)
  if not c.wc and not c.head then
    add("c", a.kind == "jj" and "cherry-pick it under @" or "cherry-pick it onto HEAD", function()
      rw.cherry_pick(a, c)
    end)
  end
  if a.kind == "jj" or c.head then
    add("p", a.kind == "jj" and "pick another commit in after it (hash, bookmark)" or "cherry-pick a commit onto it (hash, branch)", function()
      rw.pick_into(a, c)
    end)
  end
  if a.kind == "jj" and not c.immutable then
    add("S", "split it", function()
      rw.split(a, c)
    end)
  end
  add("P", "reorder plan for the branch", function()
    require("rift.plan").open(self)
  end)
  add("b", a.kind == "jj" and "set a bookmark here" or "new branch here", function()
    rw.bookmark(a, c)
  end)
  add("u", a.kind == "jj" and "undo the last jj operation" or "undo the last change to the branch (reflog)", function()
    ops.undo(a)
  end)
  add("y", "copy " .. (a.kind == "jj" and "change id" or "commit id"), function()
    self:copy()
  end)
  require("rift.picker").select(items, { title = c.short .. " · " .. (c.subject or "(no description)"), preview = false }, function(item)
    item.run()
  end)
end

function Log:help()
  local describe = function(name)
    return M.actions[name] and M.actions[name][1] or name
  end
  -- C / A only while a commit is being edited or a rebase is stopped.
  local groups = {}
  for _, g in ipairs(HELP_GROUPS) do
    groups[#groups + 1] = { g[1], vim.tbl_filter(function(name)
      return self.state or (name ~= "finish" and name ~= "abort")
    end, g[2]) }
  end
  require("rift.help").open(nil, {
    groups = groups,
    scopes = { "log" },
    adapter = self.adapter,
    describe = describe,
    extra = { { "⏎ (right)", "open the file's diff from the commit pane" } },
  })
end

function Log:cleanup()
  if self.cleaned then
    return
  end
  self.cleaned = true
  self.gen = self.gen + 1
  if self.augroup then
    pcall(api.nvim_del_augroup_by_id, self.augroup)
  end
  for _, buf in ipairs({ self.buf, self.pbuf }) do
    if buf and api.nvim_buf_is_valid(buf) then
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
  end
  logs[self.tab] = nil
end

function Log:close()
  if self.closing or self.cleaned then
    return
  end
  self.closing = true
  if self.tab and api.nvim_tabpage_is_valid(self.tab) then
    if #api.nvim_list_tabpages() == 1 then
      vim.cmd("tabnew")
    end
    pcall(vim.cmd, api.nvim_tabpage_get_number(self.tab) .. "tabclose!")
  end
  self:cleanup()
  if self.prev_tab and api.nvim_tabpage_is_valid(self.prev_tab) then
    pcall(api.nvim_set_current_tabpage, self.prev_tab)
  end
end

-- Public -------------------------------------------------------------------------------------------

--- Open the commit graph. opts: { adapter?, revs? }
function M.open(opts)
  opts = opts or {}
  local a = opts.adapter or require("rift")._detect(opts)
  if not a then
    return
  end
  local l = Log.new(a, opts)
  l:create_layout()
  l:render()
  l:refresh({ focus_head = true })
  return l
end

M.Log = Log

return M
