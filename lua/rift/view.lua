-- The rift view: one tabpage with the panel and two diff windows.
local api = vim.api
local config = require("rift.config")
local util = require("rift.util")
local spec_mod = require("rift.spec")
local panel = require("rift.panel")

local View = {}
View.__index = View

---@type table<integer, table> tabpage -> view
local views = {}

function View.get(tab)
  tab = tab or api.nvim_get_current_tabpage()
  local v = views[tab]
  if v and v:valid() then
    return v
  end
end

--- Every open rift view, as a list.
function View.all()
  local out = {}
  for _, v in pairs(views) do
    out[#out + 1] = v
  end
  return out
end

-- Window and buffer setup ----------------------------------------------------

local function set_wo(win, opts)
  for k, v in pairs(opts) do
    pcall(api.nvim_set_option_value, k, v, { win = win, scope = "local" })
  end
end

local function scratch(name)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  if name then
    local ok = pcall(api.nvim_buf_set_name, buf, name)
    local n = 1
    while not ok and n < 50 do
      n = n + 1
      ok = pcall(api.nvim_buf_set_name, buf, name .. " (" .. n .. ")")
    end
  end
  return buf
end

---@param adapter table
---@param opts? { tree?: boolean }
function View.new(adapter, opts)
  opts = opts or {}
  local self = setmetatable({
    adapter = adapter,
    mode = "files",
    tree = config.options.panel.tree,
    collapsed = {},
    cache = {}, -- "<id>:<path>" -> buf
    scratch_bufs = {},
    real_maps = {}, -- buf -> { lhs -> saved mapping or false }
    gen = 0,
    files = {},
    order = {},
  }, View)
  return self
end

function View:valid()
  return self.tab and api.nvim_tabpage_is_valid(self.tab) and self.wins and self.wins.left
    and api.nvim_win_is_valid(self.wins.left) and api.nvim_win_is_valid(self.wins.right)
end

function View:create_layout()
  local prev_tab = api.nvim_get_current_tabpage()
  vim.cmd("tabnew")
  self.prev_tab = prev_tab
  self.tab = api.nvim_get_current_tabpage()
  local initial = api.nvim_get_current_buf()
  local right = api.nvim_get_current_win()
  vim.cmd("leftabove vsplit")
  local left = api.nvim_get_current_win()
  self.wins = { left = left, right = right }
  self.placeholder = { left = scratch(), right = scratch() }
  self.scratch_bufs[#self.scratch_bufs + 1] = self.placeholder.left
  self.scratch_bufs[#self.scratch_bufs + 1] = self.placeholder.right
  api.nvim_win_set_buf(left, self.placeholder.left)
  api.nvim_win_set_buf(right, self.placeholder.right)
  if api.nvim_buf_is_valid(initial) and api.nvim_buf_get_name(initial) == "" and not vim.bo[initial].modified then
    pcall(api.nvim_buf_delete, initial, { force = true })
  end
  self.panel_buf = scratch("rift://panel/" .. self.tab)
  self.scratch_bufs[#self.scratch_bufs + 1] = self.panel_buf
  vim.bo[self.panel_buf].filetype = "rift"
  vim.bo[self.panel_buf].modifiable = false
  self:open_panel()
  vim.t[self.tab].rift = true
  views[self.tab] = self
  self:install_panel_keys()
  self:install_autocmds()
  self:open_hints()
end

-- The hint bar ---------------------------------------------------------------------
-- One line across the bottom of the rift tab, just above Neovim's statusline, with the
-- keys for the window you're in. It's a real window (a float would hide the last line
-- of each pane), and focus never stays in it.

local HINTS_NS = api.nvim_create_namespace("rift_hints")

function View:open_hints()
  if self.wins.hints and api.nvim_win_is_valid(self.wins.hints) then
    return
  end
  if not (self.hints_buf and api.nvim_buf_is_valid(self.hints_buf)) then
    self.hints_buf = scratch("rift://hints/" .. self.tab)
    self.scratch_bufs[#self.scratch_bufs + 1] = self.hints_buf
    vim.bo[self.hints_buf].modifiable = false
  end
  local cur = api.nvim_get_current_win()
  self.moving_hints = true
  vim.cmd("botright 1split")
  local win = api.nvim_get_current_win()
  self.wins.hints = win
  api.nvim_win_set_buf(win, self.hints_buf)
  set_wo(win, {
    number = false,
    relativenumber = false,
    signcolumn = "no",
    foldcolumn = "0",
    statuscolumn = "",
    cursorline = false,
    wrap = false,
    spell = false,
    list = false,
    winbar = "",
    winfixheight = true,
    winhighlight = "Normal:RiftNormal,EndOfBuffer:RiftNormal",
  })
  api.nvim_win_set_height(win, 1)
  if api.nvim_win_is_valid(cur) then
    api.nvim_set_current_win(cur)
  end
  self.moving_hints = false
  self:update_hints()
end

--- Put the hint bar back at the very bottom, after a split opened below it.
function View:hints_to_bottom()
  local win = self.wins.hints
  if win and api.nvim_win_is_valid(win) then
    self.moving_hints = true
    pcall(api.nvim_win_close, win, true)
    self.moving_hints = false
  end
  self.wins.hints = nil
  self:open_hints()
end

function View:update_hints()
  local win = self.wins and self.wins.hints
  if not (win and api.nvim_win_is_valid(win) and self.hints_buf) then
    return
  end
  -- The window you're in: the last one WinEnter saw (rift moves buffers around in
  -- other windows, which briefly makes them current).
  local focus = self.focus_win
  if not (focus and api.nvim_win_is_valid(focus)) then
    focus = api.nvim_get_current_win()
  end
  -- Too wide: cut from the end, so the first keys always show.
  local fmt = (require("rift.panel").hints(self, focus) or "") .. "%<"
  local ok, r = pcall(api.nvim_eval_statusline, fmt, { winid = win, highlights = true, maxwidth = api.nvim_win_get_width(win) })
  if not ok then
    return
  end
  local buf = self.hints_buf
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, { r.str })
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, HINTS_NS, 0, -1)
  for i, h in ipairs(r.highlights or {}) do
    local stop = r.highlights[i + 1] and r.highlights[i + 1].start or #r.str
    if h.group and h.group ~= "" and stop > h.start then
      pcall(api.nvim_buf_set_extmark, buf, HINTS_NS, 0, h.start, { end_col = stop, hl_group = h.group })
    end
  end
end

function View:open_panel()
  local o = config.options.panel
  local cmd = (o.position == "right" and "botright" or "topleft") .. " vertical " .. o.width .. "split"
  api.nvim_set_current_win(self.wins.left)
  vim.cmd(cmd)
  local win = api.nvim_get_current_win()
  self.wins.panel = win
  api.nvim_win_set_buf(win, self.panel_buf)
  set_wo(win, {
    number = false,
    relativenumber = false,
    signcolumn = "no",
    foldcolumn = "0",
    statuscolumn = "",
    cursorline = true,
    wrap = false,
    spell = false,
    list = false,
    winfixwidth = true,
    winhighlight = "Normal:RiftNormal,EndOfBuffer:RiftNormal,SignColumn:RiftNormal,WinBar:RiftNormal,WinBarNC:RiftNormal",
  })
  if self.wins.hints and api.nvim_win_is_valid(self.wins.hints) then
    self:hints_to_bottom()
  end
  vim.cmd("wincmd =")
  api.nvim_win_set_width(win, o.width)
end

-- Keymaps -----------------------------------------------------------------------

-- The status view's conflict keys (co, ct, cb, c0, ]x, [x, gr) exist only while it lists a
-- conflicted file. Mapped all the time, they'd make c (commit) wait for a second key.
local CONFLICT_ACTIONS = {
  ours = true,
  theirs = true,
  both = true,
  none = true,
  next_conflict = true,
  prev_conflict = true,
  mark_resolved = true,
}
View.CONFLICT_ACTIONS = CONFLICT_ACTIONS

--- Map the panel's keys; `conflicts` adds the status view's conflict keys.
function View:install_panel_keys(conflicts)
  conflicts = conflicts == true
  if self.panel_conflict_keys == conflicts then
    return
  end
  self.panel_conflict_keys = conflicts
  local buf = self.panel_buf
  local km = config.options.keymaps
  local keys, dropped = {}, {}
  for lhs, action in pairs(km.panel) do
    if action then
      keys[lhs] = { panel = action }
    end
  end
  for lhs, action in pairs(km.status or {}) do
    if action and (conflicts or not CONFLICT_ACTIONS[action]) then
      keys[lhs] = keys[lhs] or {}
      keys[lhs].status = action
    elseif action then
      dropped[#dropped + 1] = lhs
    end
  end
  for lhs, action in pairs(km.pr or {}) do
    if action then
      keys[lhs] = keys[lhs] or {}
      keys[lhs].pr = action
    end
  end
  for lhs, k in pairs(keys) do
    -- `z` (stash) waits for a second key so zM / zR still work.
    local prefix = false
    for other in pairs(keys) do
      if other ~= lhs and vim.startswith(other, lhs) then
        prefix = true
      end
    end
    vim.keymap.set("n", lhs, function()
      if k.status and self.mode == "status" then
        require("rift.status").run(k.status)
      elseif k.pr and require("rift.pr").state(self) then
        require("rift.pr").run(k.pr)
      elseif k.panel then
        require("rift.actions").run(k.panel)
      end
    end, { buffer = buf, nowait = not prefix, silent = true, desc = "rift: " .. (k.status or k.panel or k.pr) })
  end
  -- V on files, then a status key: it acts on all of them (see status.run_visual).
  local status = require("rift.status")
  for lhs, k in pairs(keys) do
    if k.status and status.PANEL_VISUAL[k.status] then
      vim.keymap.set("x", lhs, function()
        if self.mode == "status" then
          status.run_visual(self, k.status)
        end
      end, { buffer = buf, nowait = true, silent = true, desc = "rift: " .. k.status .. " the selected files" })
    end
  end
  for _, lhs in ipairs(dropped) do
    if not keys[lhs] then
      pcall(vim.keymap.del, "n", lhs, { buffer = buf })
    end
  end
  -- Distros map H / L to the previous / next buffer (LazyVim does), which would swap the
  -- panel's buffer out from under it. Where rift leaves them free, they do nothing here.
  for _, lhs in ipairs({ "H", "L" }) do
    if not keys[lhs] then
      vim.keymap.set("n", lhs, "<Nop>", { buffer = buf })
    end
  end
end

--- Map `lhs` in `mode` on `buf`. On your real files the mapping it replaces
--- is saved and put back when rift closes.
function View:map_buf(buf, mode, lhs, fn, real, desc)
  if real then
    local saved = self.real_maps[buf] or {}
    local key = mode .. " " .. lhs
    if saved[key] == nil then
      local old = api.nvim_buf_call(buf, function()
        return vim.fn.maparg(lhs, mode, false, true)
      end)
      saved[key] = (old and old.buffer == 1) and old or false
    end
    self.real_maps[buf] = saved
  end
  vim.keymap.set(mode, lhs, fn, { buffer = buf, silent = true, desc = desc })
end

local function map_diff_keys(self, buf, real)
  local maps = vim.tbl_extend("force", {}, config.options.keymaps.diff)
  if not real then
    maps = vim.tbl_extend("force", maps, config.options.keymaps.scratch)
  end
  for lhs, action in pairs(maps) do
    if action then
      self:map_buf(buf, "n", lhs, function()
        if View.get() then
          require("rift.actions").run(action)
        else
          -- This is your file, opened outside rift: behave normally.
          api.nvim_feedkeys(vim.keycode(lhs), "n", false)
        end
      end, real, "rift: " .. action)
    end
  end
end

function View:unmap_real_buffers()
  for buf, saved in pairs(self.real_maps) do
    if api.nvim_buf_is_valid(buf) then
      for key, old in pairs(saved) do
        local mode, lhs = key:match("^(%a) (.+)$")
        pcall(vim.keymap.del, mode, lhs, { buffer = buf })
        if old then
          api.nvim_buf_call(buf, function()
            pcall(vim.fn.mapset, mode, false, old)
          end)
        end
      end
    end
  end
  self.real_maps = {}
end

-- Autocommands -------------------------------------------------------------------

function View:install_autocmds()
  local group = api.nvim_create_augroup("rift_view_" .. self.tab, { clear = true })
  self.augroup = group
  local refresh = util.debounce(150, function()
    if self:valid() then
      self:refresh()
    end
  end)
  self.debounced_refresh = refresh
  api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(ev)
      local name = api.nvim_buf_get_name(ev.buf)
      if util.relpath(self.adapter.root, name) then
        refresh()
      end
    end,
  })
  api.nvim_create_autocmd("FocusGained", {
    group = group,
    callback = function()
      if api.nvim_get_current_tabpage() == self.tab then
        refresh()
      end
    end,
  })
  api.nvim_create_autocmd("TabClosed", {
    group = group,
    callback = function()
      if not api.nvim_tabpage_is_valid(self.tab) then
        self:cleanup()
      end
    end,
  })
  -- The bar follows focus, and never keeps it.
  api.nvim_create_autocmd("WinEnter", {
    group = group,
    callback = function()
      if api.nvim_get_current_tabpage() ~= self.tab or self.moving_hints then
        return
      end
      if api.nvim_get_current_win() == self.wins.hints then
        vim.schedule(function()
          if api.nvim_get_current_win() == self.wins.hints then
            vim.cmd("wincmd p")
          end
        end)
        return
      end
      self.focus_win = api.nvim_get_current_win()
      self:update_hints()
    end,
  })
  api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      self:update_hints()
    end,
  })
  api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(ev)
      local win = tonumber(ev.match)
      if win == self.wins.hints then
        self.wins.hints = nil
        return
      end
      if self.closing or self.cleaned or self.toggling_panel then
        return
      end
      if win == self.wins.theirs then
        self.wins.theirs = nil
        return
      end
      if win == self.wins.left or win == self.wins.right then
        vim.schedule(function()
          self:close()
        end)
      elseif win == self.wins.panel then
        self.wins.panel = nil
      end
    end,
  })
  api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = function()
      require("rift.highlights").setup()
    end,
  })
end

-- Content buffers ----------------------------------------------------------------

local function to_lines(content)
  local max = config.options.max_file_size
  if #content > max then
    return { ("[file too large to show: %.1f MB]"):format(#content / 1024 / 1024) }, false
  end
  if content:find("\0", 1, true) then
    return { ("[binary file, %d bytes]"):format(#content) }, false
  end
  local lines = vim.split(content, "\n", { plain = true })
  if lines[#lines] == "" then
    lines[#lines] = nil
  end
  local dos = #lines > 0
  for _, l in ipairs(lines) do
    if l:sub(-1) ~= "\r" then
      dos = false
      break
    end
  end
  if dos then
    for i, l in ipairs(lines) do
      lines[i] = l:sub(1, -2)
    end
  end
  return lines, true, dos
end

local function set_filetype(buf, path)
  local ft = vim.filetype.match({ filename = path, buf = buf })
  if ft then
    pcall(function()
      vim.bo[buf].filetype = ft
    end)
  end
  pcall(vim.diagnostic.enable, false, { bufnr = buf })
end

--- Read-only buffer with `path` as of commit `id` (empty when missing).
function View:rev_buf(id, path)
  local key = (id or "null") .. ":" .. path
  local buf = self.cache[key]
  if buf and api.nvim_buf_is_valid(buf) then
    return buf
  end
  local content = id and self.adapter:show(id, path) or nil
  buf = self.cache[key]
  if buf and api.nvim_buf_is_valid(buf) then
    return buf -- loaded concurrently (e.g. prefetch)
  end
  buf = scratch(("rift://%s/%s"):format(id and self.adapter:short(id) or "null", path))
  local lines, text, dos = { }, true, false
  if content then
    lines, text, dos = to_lines(content)
  end
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  if dos then
    vim.bo[buf].fileformat = "dos"
  end
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  vim.b[buf].rift_missing = content == nil
  if text then
    set_filetype(buf, path)
  end
  map_diff_keys(self, buf, false)
  self.cache[key] = buf
  self.scratch_bufs[#self.scratch_bufs + 1] = buf
  return buf
end

--- A read-only buffer of `lines` that rift keeps up to date (conflict sides).
--- One per `name`; reused, with its contents replaced.
function View:text_buf(name, path, lines)
  self.text_bufs = self.text_bufs or {}
  local buf = self.text_bufs[name]
  if not (buf and api.nvim_buf_is_valid(buf)) then
    buf = scratch("rift://" .. name)
    set_filetype(buf, path)
    map_diff_keys(self, buf, false)
    self.text_bufs[name] = buf
    self.scratch_bufs[#self.scratch_bufs + 1] = buf
  end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  return buf
end

--- Your real file, editable.
function View:real_buf(path)
  local abs = util.join(self.adapter.root, path)
  local buf = vim.fn.bufadd(abs)
  vim.bo[buf].buflisted = true
  vim.fn.bufload(buf)
  map_diff_keys(self, buf, true)
  return buf
end

-- Loading ----------------------------------------------------------------------------

function View:render()
  panel.render(self)
end

--- Load a spec (what to compare). Runs async.
---@param spec table
---@param opts? { keep?: boolean, keep_steps?: boolean, path?: string }
function View:load(spec, opts)
  opts = opts or {}
  self.gen = self.gen + 1
  local gen = self.gen
  if not opts.keep_steps then
    self.steps = nil
  end
  local keep_path = opts.path or (opts.keep and self.files[self.current or 0] and self.files[self.current].path)
  self.mode = "files"
  self:install_panel_keys(false)
  self.history = nil
  self.spec = spec
  self.error = nil
  -- A PR reads its commits with git, even in a jj repo.
  require("rift.pr").sync_adapter(self)
  if not opts.keep then
    self.loading = true
    self:render()
  end
  util.spawn(function()
    local a = self.adapter
    local resolved, err = spec_mod.resolve(a, spec)
    if gen ~= self.gen or not self:valid() then
      return
    end
    if not resolved then
      self.loading, self.error, self.files = false, err, {}
      self:render()
      return
    end
    local files, ferr = a:changed_files(resolved.left, resolved.right)
    if gen ~= self.gen or not self:valid() then
      return
    end
    self.loading = false
    self.resolved = resolved
    if not files then
      self.error, self.files = ferr, {}
      self:render()
      return
    end
    self.files = files
    self.tree_root = panel.build_tree(files, config.options.panel.compact_dirs)
    self.order = panel.display_order(self)
    -- Keep the same file selected across refreshes and commit steps.
    local target
    if keep_path then
      for i, f in ipairs(files) do
        if f.path == keep_path or f.old_path == keep_path then
          target = i
          break
        end
      end
    end
    target = target or self.order[1]
    self.current = target
    self:render()
    if target then
      self:open_file(target, { preserve = opts.keep and keep_path == files[target].path })
    else
      self:show_empty()
    end
    if a.stats then
      local stats = a:stats(resolved.left, resolved.right)
      if gen ~= self.gen or not self:valid() then
        return
      end
      for _, f in ipairs(self.files) do
        local s = stats[f.path]
        if s then
          f.added, f.removed, f.binary = s.added, s.removed, s.binary
        end
      end
      self:render()
    end
  end)
end

function View:refresh()
  if self.mode == "status" then
    return require("rift.status").load(self, { keep = true })
  end
  if self.mode == "history" and self.history then
    return self:load_history(self.history.path, { keep = true, back = self.history.back })
  end
  if self.spec then
    self:load(self.spec, { keep = true, keep_steps = true })
  end
end

function View:show_empty()
  self:set_diff(self.placeholder.left, self.placeholder.right, "", "", nil)
end

-- Diff display -----------------------------------------------------------------------

local winbar = util.winbar

--- Close the third (theirs) window of the conflict layout, if it's open.
function View:close_theirs()
  local T = self.wins.theirs
  self.wins.theirs = nil
  if T and api.nvim_win_is_valid(T) then
    pcall(api.nvim_win_call, T, function()
      vim.cmd("diffoff")
    end)
    pcall(api.nvim_win_close, T, true)
    self:fix_widths()
  end
end

--- Even out the diff windows, keeping the panel's width.
function View:fix_widths()
  local P = self.wins.panel
  api.nvim_win_call(self.wins.right, function()
    vim.cmd("wincmd =")
  end)
  if P and api.nvim_win_is_valid(P) then
    api.nvim_win_set_width(P, config.options.panel.width)
  end
end

--- Three panes for a conflicted file: ours | the result (your file) | theirs.
--- Returns true when the same buffers were already showing (opts.preserve).
function View:set_merge(obuf, rbuf, tbuf, obar, rbar, tbar, opts)
  opts = opts or {}
  local L, R, T = self.wins.left, self.wins.right, self.wins.theirs
  local function bars()
    vim.wo[L].winbar = obar
    vim.wo[R].winbar = rbar
    vim.wo[T].winbar = tbar
  end
  if T and api.nvim_win_is_valid(T) and opts.preserve and api.nvim_win_get_buf(L) == obuf and api.nvim_win_get_buf(R) == rbuf and api.nvim_win_get_buf(T) == tbuf then
    bars()
    api.nvim_win_call(R, function()
      vim.cmd("diffupdate")
    end)
    return true
  end
  for _, w in ipairs({ L, R, T }) do
    if w and api.nvim_win_is_valid(w) then
      api.nvim_win_call(w, function()
        vim.cmd("diffoff")
      end)
    end
  end
  if not (T and api.nvim_win_is_valid(T)) then
    T = api.nvim_open_win(tbuf, false, { split = "right", win = R })
    self.wins.theirs = T
    self:fix_widths()
  else
    api.nvim_win_set_buf(T, tbuf)
  end
  api.nvim_win_set_buf(L, obuf)
  api.nvim_win_set_buf(R, rbuf)
  bars()
  for _, w in ipairs({ L, R, T }) do
    api.nvim_win_call(w, function()
      vim.cmd("diffthis")
    end)
    set_wo(w, { foldlevel = 0 })
  end
  pcall(vim.cmd, "syncbind")
  if config.options.focus == "diff" and not opts.no_focus then
    api.nvim_set_current_win(R)
  end
  return false
end

function View:set_diff(lbuf, rbuf, lbar, rbar, opts)
  opts = opts or {}
  if self.wins.theirs then
    self:close_theirs()
    opts = vim.tbl_extend("force", opts, { preserve = false })
  end
  local L, R = self.wins.left, self.wins.right
  local cur_l, cur_r = api.nvim_win_get_buf(L), api.nvim_win_get_buf(R)
  local same = cur_l == lbuf and cur_r == rbuf
  local function bars()
    -- Set after the buffer swap: switching buffers restores per-buffer window options.
    vim.wo[L].winbar = lbar
    vim.wo[R].winbar = rbar
  end
  if same and opts.preserve then
    bars()
    api.nvim_win_call(R, function()
      vim.cmd("diffupdate")
    end)
    return
  end
  for _, w in ipairs({ L, R }) do
    api.nvim_win_call(w, function()
      vim.cmd("diffoff")
    end)
  end
  api.nvim_win_set_buf(L, lbuf)
  api.nvim_win_set_buf(R, rbuf)
  bars()
  if lbuf == self.placeholder.left then
    return
  end
  for _, w in ipairs({ L, R }) do
    api.nvim_win_call(w, function()
      vim.cmd("diffthis")
    end)
    set_wo(w, { foldlevel = 0 })
  end
  -- Put the cursor on the first change.
  api.nvim_win_call(R, function()
    api.nvim_win_set_cursor(R, { 1, 0 })
    if vim.fn.diff_hlID(1, 1) == 0 then
      pcall(vim.cmd, "keepjumps normal! ]c")
    end
    pcall(vim.cmd, "normal! zz")
  end)
  pcall(vim.cmd, "syncbind")
  if config.options.focus == "diff" and not opts.no_focus then
    api.nvim_set_current_win(R)
  end
end

function View:left_rev_label(r)
  local a = self.adapter
  if r.merge_base then
    return a:short(r.merge_base) .. " merge base"
  end
  if r.spec.kind == "commit" then
    return r.left_label
  end
  return r.left_label .. " " .. a:short(r.left)
end

function View:open_file(idx, opts)
  if self.mode == "status" then
    return require("rift.status").open_file(self, idx, opts)
  end
  require("rift.pr").sync_adapter(self)
  opts = opts or {}
  local f = self.files[idx]
  if not f then
    return
  end
  self.current = idx
  self:render()
  local token = {}
  self.open_token = token
  local r = self.resolved
  util.spawn(function()
    local lpath = f.old_path or f.path
    local lbuf
    if f.status == "A" or f.status == "?" then
      lbuf = self:rev_buf(nil, f.path)
    else
      lbuf = self:rev_buf(r.left, lpath)
    end
    local rbuf, badge
    if f.status == "D" then
      rbuf, badge = self:rev_buf(nil, f.path), "deleted"
    elseif r.right == nil then
      rbuf, badge = self:real_buf(f.path), "editable"
    else
      rbuf, badge = self:rev_buf(r.right, f.path), "read-only"
    end
    if self.open_token ~= token or not self:valid() then
      return
    end
    local lbadge = (f.status == "A" or f.status == "?") and "new file" or nil
    self:set_diff(
      lbuf,
      rbuf,
      winbar(self:left_rev_label(r), lpath, lbadge),
      winbar(r.right_label, f.path, badge, true),
      opts
    )
    if self.spec and self.spec.pr then
      require("rift.pr").decorate(self, f, lbuf, rbuf)
    end
    self:prefetch(idx)
  end)
end

--- Warm the cache for the next file so <Tab> feels instant.
function View:prefetch(idx)
  local pos
  for i, v in ipairs(self.order) do
    if v == idx then
      pos = i
    end
  end
  local nxt = pos and self.order[pos + 1]
  local f = self.mode == "files" and nxt and self.files[nxt]
  local r = self.resolved
  if not f or f.status == "A" or f.status == "?" then
    return
  end
  util.spawn(function()
    self:rev_buf(r.left, f.old_path or f.path)
  end)
end

-- Navigation ----------------------------------------------------------------------------

function View:focus_line_of(idx)
  local win = self.wins.panel
  local lnum = panel.line_of(self, idx)
  if win and api.nvim_win_is_valid(win) and lnum then
    api.nvim_win_set_cursor(win, { lnum, 0 })
  end
end

function View:expand_to(idx)
  local f = self.files[idx]
  if not f then
    return
  end
  local dir = util.dirname(f.path)
  local changed = false
  for path in pairs(self.collapsed) do
    if dir == path or dir:sub(1, #path + 1) == path .. "/" then
      self.collapsed[path] = nil
      changed = true
    end
  end
  return changed
end

function View:next_file(step)
  if self.mode == "history" then
    return self:next_entry(step)
  end
  local order = self.order
  if #order == 0 then
    return
  end
  local pos = 0
  for i, v in ipairs(order) do
    if v == self.current then
      pos = i
    end
  end
  local nxt = order[((pos - 1 + step) % #order) + 1]
  self:expand_to(nxt)
  self:open_file(nxt)
  self:focus_line_of(nxt)
end

function View:item_at_cursor()
  local win = self.wins.panel
  if not (win and api.nvim_win_is_valid(win)) then
    return
  end
  local lnum = api.nvim_win_get_cursor(win)[1]
  return self.line_map and self.line_map[lnum] or nil
end

function View:select()
  local item = self:item_at_cursor()
  if not item then
    return
  end
  if item.kind == "section" then
    require("rift.status").toggle_section(self, item.name)
  elseif item.kind == "dir" then
    self.collapsed[item.path] = not self.collapsed[item.path] or nil
    self:render()
  elseif item.kind == "file" then
    self:open_file(item.idx)
  elseif item.kind == "entry" then
    self:open_entry(item.idx)
  end
end

function View:collapse()
  local item = self:item_at_cursor()
  if not item or item.kind == "entry" then
    return
  end
  if self.mode == "status" then
    local name = item.kind == "section" and item.name or self.files[item.idx].section
    if not self.section_collapsed[name] then
      require("rift.status").toggle_section(self, name)
    end
    for lnum, it in pairs(self.line_map) do
      if it and it.kind == "section" and it.name == name then
        api.nvim_win_set_cursor(self.wins.panel, { lnum, 0 })
      end
    end
    return
  end
  if item.kind == "dir" and not self.collapsed[item.path] then
    self.collapsed[item.path] = true
    return self:render()
  end
  -- Otherwise fold the closest visible folder that contains this row.
  local p = item.kind == "dir" and item.path or self.files[item.idx].path
  local best
  for _, it in pairs(self.line_map) do
    if it and it.kind == "dir" and it.path ~= p and p:sub(1, #it.path + 1) == it.path .. "/" then
      if not best or #it.path > #best then
        best = it.path
      end
    end
  end
  if not best then
    return
  end
  self.collapsed[best] = true
  self:render()
  for lnum, it in pairs(self.line_map) do
    if it and it.kind == "dir" and it.path == best then
      api.nvim_win_set_cursor(self.wins.panel, { lnum, 0 })
    end
  end
end

function View:set_all_collapsed(collapsed)
  if self.mode == "status" then
    for _, sec in ipairs(self.status_info and self.status_info.sections or {}) do
      self.section_collapsed[sec.name] = collapsed or nil
    end
    require("rift.status").compute_order(self)
    return self:render()
  end
  self.collapsed = {}
  if collapsed and self.tree_root then
    local function walk(node)
      for _, d in ipairs(node.dir_list) do
        self.collapsed[d.path] = true
        walk(d)
      end
    end
    walk(self.tree_root)
  end
  self:render()
end

function View:toggle_tree()
  if self.mode == "status" then
    return
  end
  self.tree = not self.tree
  self.order = panel.display_order(self)
  self:render()
  if self.current then
    self:focus_line_of(self.current)
  end
end

function View:toggle_merge_base()
  if self.mode ~= "files" or not (self.resolved and self.resolved.base_toggle) or self.steps and self.steps.index then
    return util.notify("merge base only applies to branch comparisons")
  end
  local spec = vim.deepcopy(self.spec)
  spec.merge_base = not spec.merge_base
  util.notify(spec.merge_base and "diffing from the merge base" or "direct two-point diff")
  self:load(spec, { keep = true })
end

-- Commit stepping ----------------------------------------------------------------------

local function reverse(list)
  local out = {}
  for i = #list, 1, -1 do
    out[#out + 1] = list[i]
  end
  return out
end

--- Commits in the current range, oldest first.
function View:range_commits()
  local a, r = self.adapter, self.resolved
  local list = a:commits(r.left, r.head)
  if r.spec.kind == "working" then
    list = vim.tbl_filter(function(c)
      return c.id ~= a.wc
    end, list)
  end
  if #list == 0 then
    -- No commits in the view itself (working copy changes): step through
    -- the branch since its merge base instead.
    list = a:log()
    if a.kind == "jj" then
      list = vim.tbl_filter(function(c)
        return c.id ~= a.wc
      end, list)
    end
  end
  return reverse(list)
end

function View:step(dir)
  if self.mode == "history" then
    return self:next_entry(dir)
  end
  if self.mode == "status" then
    return util.notify("2 opens the commit graph to step through commits")
  end
  util.spawn(function()
    local steps = self.steps
    local idx
    if not (steps and steps.index) then
      if not self.resolved then
        return
      end
      local commits = self:range_commits()
      if #commits == 0 then
        return util.notify("no commits to step through")
      end
      steps = { commits = commits, base_spec = self.spec }
      self.steps = steps
      idx = dir > 0 and 1 or #commits
    else
      idx = steps.index + dir
      if idx > #steps.commits then
        if steps.base_spec then
          return self:back()
        end
        return util.notify("newest commit")
      elseif idx < 1 then
        return util.notify("oldest commit")
      end
    end
    steps.index = idx
    local c = steps.commits[idx]
    local path = self.files[self.current or 0] and self.files[self.current].path
    self:load({ kind = "commit", id = c.id, short = c.short, subject = c.subject, author = c.author, date = c.date }, {
      keep_steps = true,
      path = path,
    })
  end)
end

function View:back()
  if self.mode == "history" and self.history and self.history.back then
    local b = self.history.back
    if b.status then
      return require("rift.status").load(self, { path = b.path })
    end
    return self:load(b.spec, { path = b.path })
  end
  local steps = self.steps
  if not (steps and steps.base_spec) then
    return util.notify("nothing to go back to")
  end
  local path = self.files[self.current or 0] and self.files[self.current].path
  self.steps = nil
  self:load(steps.base_spec, { path = path })
end

--- Open one commit with a list of neighbours to step through with ]r/[r.
---@param commits table[] newest first (log order)
function View:load_commit_in(commits, index, path)
  local oldest_first = reverse(commits)
  local i = #commits - index + 1
  self.steps = { commits = oldest_first, index = i, base_spec = nil }
  local c = oldest_first[i]
  self:load({ kind = "commit", id = c.id, short = c.short, subject = c.subject, author = c.author, date = c.date }, {
    keep_steps = true,
    path = path,
  })
end

-- History ---------------------------------------------------------------------------------

function View:current_path()
  if self.mode == "history" and self.history then
    return self.history.path
  end
  local item = self:item_at_cursor()
  if api.nvim_get_current_win() == self.wins.panel and item and item.kind == "file" then
    return self.files[item.idx].path
  end
  local f = self.files[self.current or 0]
  return f and f.path
end

function View:load_history(path, opts)
  opts = opts or {}
  self.gen = self.gen + 1
  local gen = self.gen
  local back = opts.back
  if back == nil and self.mode == "files" and self.spec then
    back = { spec = self.spec, path = path }
  elseif back == nil and self.mode == "status" then
    back = { status = true, path = path }
  end
  local keep_id = opts.keep and self.history and self.history.entries and self.history.entries[self.current or 0]
  self.mode = "history"
  self:install_panel_keys(false)
  self.steps = nil
  self.error = nil
  self.history = { path = path, back = back, entries = opts.keep and self.history and self.history.entries or nil }
  if not opts.keep then
    self.current = nil
  end
  self:render()
  util.spawn(function()
    local a = self.adapter
    local ok, err = a:snapshot()
    if not ok then
      self.error = err
      return self:render()
    end
    local entries, info = a:history(path, { all = self.history_all })
    if gen ~= self.gen or not self:valid() then
      return
    end
    self.history.entries = entries
    self.history.info = info or {}
    local target = 1
    if keep_id then
      for i, e in ipairs(entries) do
        if e.id == keep_id.id then
          target = i
        end
      end
    end
    if #entries == 0 then
      self.current = nil
      self:render()
      return self:show_empty()
    end
    self:open_entry(target, { preserve = opts.keep })
  end)
end

function View:open_entry(idx, opts)
  opts = opts or {}
  local h = self.history
  local e = h and h.entries and h.entries[idx]
  if not e then
    return
  end
  self.current = idx
  self:render()
  self:focus_line_of(idx)
  local token = {}
  self.open_token = token
  util.spawn(function()
    local a = self.adapter
    if not e.parent then
      if e.worktree then
        e.parent = a.kind == "jj" and a:parent(a.wc) or a:head()
      else
        e.parent = a:parent(e.id)
      end
    end
    local lpath = e.old_path or e.path
    local lbuf = e.status == "A" and self:rev_buf(nil, e.path) or self:rev_buf(e.parent, lpath)
    local rbuf, badge
    if e.status == "D" then
      rbuf, badge = self:rev_buf(nil, e.path), "deleted"
    elseif e.worktree then
      rbuf, badge = self:real_buf(e.path), "editable"
    else
      rbuf, badge = self:rev_buf(e.id, e.path), "read-only"
    end
    if self.open_token ~= token or not self:valid() then
      return
    end
    self:set_diff(
      lbuf,
      rbuf,
      winbar(a:short(e.parent) .. " parent", lpath),
      winbar(e.worktree and self.adapter.kind == "jj" and "@ working copy" or e.worktree and "working tree" or e.short, e.path, badge, true),
      opts
    )
  end)
end

function View:next_entry(step)
  local h = self.history
  if not (h and h.entries and #h.entries > 0) then
    return
  end
  -- In history, ]r (step > 0) means newer, which is up the list.
  local idx = (self.current or 1) - step
  if idx < 1 then
    return util.notify("newest commit")
  elseif idx > #h.entries then
    return util.notify("oldest commit")
  end
  self:open_entry(idx)
end

--- From history, open the whole commit under the cursor.
function View:open_commit()
  if self.mode ~= "history" then
    return util.notify("O opens a commit from file history")
  end
  local item = self:item_at_cursor()
  local idx = item and item.kind == "entry" and item.idx or self.current
  local h = self.history
  local e = h.entries and h.entries[idx]
  if not e then
    return
  end
  if e.worktree then
    return self:load({ kind = "working" }, { path = e.path })
  end
  local commits = vim.tbl_filter(function(c)
    return not c.worktree
  end, h.entries)
  local pos = 1
  for i, c in ipairs(commits) do
    if c.id == e.id then
      pos = i
    end
  end
  local oldest_first = reverse(commits)
  local i = #commits - pos + 1
  self.steps = { commits = oldest_first, index = i, base_spec = nil }
  self:load({ kind = "commit", id = e.id, short = e.short, subject = e.subject, author = e.author, date = e.date }, {
    keep_steps = true,
    path = e.path,
  })
end

--- Widen file history to all of it, or narrow it back to the branch.
function View:widen()
  if self.mode ~= "history" or not self.history then
    return util.notify("W widens file history to all commits")
  end
  self.history_all = not self.history_all
  self:load_history(self.history.path, { back = self.history.back })
end

-- Misc actions --------------------------------------------------------------------------

function View:goto_file()
  local path = self:current_path()
  if not path then
    return
  end
  local abs = util.join(self.adapter.root, path)
  local line
  local pr = self.spec and self.spec.pr and self.mode == "files"
  if api.nvim_get_current_win() == self.wins.right and self.resolved and (self.resolved.right == nil or pr) then
    line = api.nvim_win_get_cursor(self.wins.right)[1]
  end
  local target = self.prev_tab
  if not (target and api.nvim_tabpage_is_valid(target)) or target == self.tab then
    vim.cmd("tabnew")
  else
    api.nvim_set_current_tabpage(target)
  end
  vim.cmd("edit " .. vim.fn.fnameescape(abs))
  if line then
    pcall(api.nvim_win_set_cursor, 0, { line, 0 })
  end
end

function View:copy_path()
  local path = self:current_path()
  if path then
    vim.fn.setreg('"', path)
    pcall(vim.fn.setreg, "+", path)
    util.notify("copied " .. path)
  end
end

function View:focus_panel()
  if not (self.wins.panel and api.nvim_win_is_valid(self.wins.panel)) then
    self:open_panel()
    self:render()
  end
  api.nvim_set_current_win(self.wins.panel)
  if self.current then
    self:focus_line_of(self.current)
  end
end

function View:toggle_panel()
  local win = self.wins.panel
  if win and api.nvim_win_is_valid(win) then
    -- With no file open the panel is all there is: hiding it would leave two
    -- empty panes.
    local right = self.wins.right
    if not (right and api.nvim_win_is_valid(right)) or api.nvim_win_get_buf(right) == self.placeholder.right then
      return util.notify("no file open, so the panel stays")
    end
    self.toggling_panel = true
    api.nvim_win_close(win, true)
    self.toggling_panel = false
    self.wins.panel = nil
    api.nvim_set_current_win(self.wins.right)
    vim.cmd("wincmd =")
  else
    local cur = api.nvim_get_current_win()
    self:open_panel()
    self:render()
    if api.nvim_win_is_valid(cur) then
      api.nvim_set_current_win(cur)
    end
  end
end

function View:cleanup()
  if self.cleaned then
    return
  end
  self.cleaned = true
  self.gen = self.gen + 1
  if self.augroup then
    pcall(api.nvim_del_augroup_by_id, self.augroup)
  end
  self:unmap_real_buffers()
  for _, buf in ipairs(self.scratch_bufs) do
    if api.nvim_buf_is_valid(buf) then
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
  end
  self.scratch_bufs, self.cache = {}, {}
  views[self.tab] = nil
end

function View:close()
  if self.closing or self.cleaned then
    return
  end
  self.closing = true
  if self.tab and api.nvim_tabpage_is_valid(self.tab) then
    for _, win in ipairs(api.nvim_tabpage_list_wins(self.tab)) do
      pcall(api.nvim_win_call, win, function()
        vim.cmd("diffoff")
      end)
    end
    if #api.nvim_list_tabpages() == 1 then
      vim.cmd("tabnew")
    end
    local nr = api.nvim_tabpage_get_number(self.tab)
    pcall(vim.cmd, nr .. "tabclose!")
  end
  self:cleanup()
  if self.prev_tab and api.nvim_tabpage_is_valid(self.prev_tab) then
    pcall(api.nvim_set_current_tabpage, self.prev_tab)
  end
end

return View
