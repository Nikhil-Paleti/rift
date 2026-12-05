-- Shared plumbing for rift's list screens (branches, stash / op log): a tab
-- with a list and a side pane, keys from the config, and the numbered keys
-- (named in the header bar, rift.headerbar) that move between status, log,
-- branches and stash.
--
-- A screen whose class sets `horizontal` puts the list across the top and a
-- pane under it: the output log, with the side pane (sbuf) to its left when
-- the window is wide enough. Otherwise the side pane is on the right.
local api = vim.api
local config = require("rift.config")
local util = require("rift.util")
local panel = require("rift.panel")
local ui = require("rift.win")

local M = {}
local screens = {} ---@type table<integer, table> tabpage -> screen

local Screen = {}
Screen.__index = Screen
M.Screen = Screen

function M.get(tab)
  tab = tab or api.nvim_get_current_tabpage()
  local s = screens[tab]
  if s and s:valid() then
    return s
  end
end

function M.all(kind)
  local out = {}
  for _, s in pairs(screens) do
    if s:valid() and (not kind or s.kind == kind) then
      out[#out + 1] = s
    end
  end
  return out
end

-- Tabs -----------------------------------------------------------------------------

--- Go to one of the four views of this repo, reusing its tab when it's open.
---@param name "status"|"log"|"branches"|"shelf"
function M.go(name, a)
  local root = a.root
  if name == "status" then
    for _, v in ipairs(require("rift.view").all()) do
      if v.adapter.root == root and v.mode == "status" then
        local entering = api.nvim_get_current_tabpage() ~= v.tab
        local stale = v.stale
        api.nvim_set_current_tabpage(v.tab)
        -- A stale view reloaded as the tab was entered; don't load it twice.
        if not (entering and stale) then
          require("rift.status").load(v)
        end
        return v
      end
    end
    return require("rift.status").open({ adapter = a })
  elseif name == "log" then
    for _, l in ipairs(require("rift.log").all()) do
      if l.adapter.root == root and not l.revs then
        if api.nvim_get_current_tabpage() ~= l.tab then
          api.nvim_set_current_tabpage(l.tab)
        else
          l:refresh()
        end
        return l
      end
    end
    return require("rift.log").open({ adapter = a })
  end
  for _, s in ipairs(M.all(name)) do
    if s.adapter.root == root then
      if api.nvim_get_current_tabpage() ~= s.tab then
        api.nvim_set_current_tabpage(s.tab)
      else
        s:refresh()
      end
      return s
    end
  end
  return require("rift." .. name).open({ adapter = a })
end

-- Layout ---------------------------------------------------------------------------

local scratch = ui.scratch
M.scratch = scratch

local set_wo = ui.set_wo

local WIN_OPTS = ui.LIST_OPTS

--- A new screen. `class` supplies kind, actions, help_groups, load, render_list,
--- render_side and winbar_keys. It may also set side_name, side_ft and side_width
--- (a fraction of the columns) for the side pane.
function M.new(class, adapter, opts)
  local s = setmetatable({ adapter = adapter, gen = 0, line_map = {}, collapsed = {}, opts = opts or {} }, class)
  return s
end

--- The table of open screens of this class, by tabpage. The graph (rift.log) keeps
--- its own, so it's not among M.all().
function Screen:registry()
  return screens
end

function Screen:valid()
  return not self.cleaned
    and self.tab ~= nil
    and api.nvim_tabpage_is_valid(self.tab)
    and self.win ~= nil
    and api.nvim_win_is_valid(self.win)
end

--- Columns from which a horizontal screen shows the side pane beside the output.
M.WIDE = 120

local function bottom_height()
  return math.max(8, math.floor(vim.o.lines * 0.38))
end

--- Horizontal screens: the output pane under the list, and the side pane to its
--- left on a wide window. Called again when the window is resized.
function Screen:arrange()
  if not (self.horizontal and self:valid()) then
    return
  end
  local cur = api.nvim_get_current_win()
  if not (self.owin and api.nvim_win_is_valid(self.owin)) then
    api.nvim_set_current_win(self.win)
    vim.cmd("botright " .. bottom_height() .. "split")
    self.owin = api.nvim_get_current_win()
    api.nvim_win_set_buf(self.owin, self.obuf)
    set_wo(self.owin, vim.tbl_extend("force", WIN_OPTS, { cursorline = false, winfixheight = true }))
  else
    api.nvim_win_set_height(self.owin, bottom_height())
  end
  local wide = vim.o.columns >= M.WIDE
  local has = self.swin and api.nvim_win_is_valid(self.swin)
  if wide and not has then
    api.nvim_set_current_win(self.owin)
    vim.cmd("leftabove vsplit")
    self.swin = api.nvim_get_current_win()
    api.nvim_win_set_buf(self.swin, self.sbuf)
    set_wo(self.swin, vim.tbl_extend("force", WIN_OPTS, { cursorline = false, winfixheight = true, winfixwidth = true }))
  elseif not wide and has then
    self.arranging = true
    pcall(api.nvim_win_close, self.swin, true)
    self.arranging = false
    self.swin = nil
  end
  if self.swin and api.nvim_win_is_valid(self.swin) then
    api.nvim_win_set_width(self.swin, math.floor(vim.o.columns * 0.36))
  end
  if api.nvim_win_is_valid(cur) then
    api.nvim_set_current_win(cur)
  else
    api.nvim_set_current_win(self.win)
  end
end

--- Is the side pane on screen?
function Screen:side_visible()
  return self.swin ~= nil and api.nvim_win_is_valid(self.swin)
end

function Screen:create_layout()
  self.prev_tab = api.nvim_get_current_tabpage()
  vim.cmd("tabnew")
  self.tab = api.nvim_get_current_tabpage()
  local initial = api.nvim_get_current_buf()
  self.win = api.nvim_get_current_win()
  self.buf = scratch("rift://" .. self.kind .. "/" .. self.tab, "rift" .. self.kind)
  self.sbuf = scratch("rift://" .. self.kind .. "/" .. self.tab .. "/" .. (self.side_name or "side"), self.side_ft or "rift" .. self.kind .. "side")
  api.nvim_win_set_buf(self.win, self.buf)
  ui.drop_empty(initial)
  set_wo(self.win, vim.tbl_extend("force", WIN_OPTS, { cursorline = true }, self.numbers and ui.NUMBER_OPTS or {}))
  if self.horizontal then
    self.obuf = scratch("rift://" .. self.kind .. "/" .. self.tab .. "/output", "rift" .. self.kind .. "output")
    self:arrange()
  else
    vim.cmd("rightbelow vsplit")
    self.swin = api.nvim_get_current_win()
    api.nvim_win_set_buf(self.swin, self.sbuf)
    set_wo(self.swin, vim.tbl_extend("force", WIN_OPTS, { cursorline = false, winfixwidth = true }))
    api.nvim_win_set_width(self.swin, math.max(40, math.floor(vim.o.columns * (self.side_width or 0.45))))
  end
  api.nvim_set_current_win(self.win)
  vim.t[self.tab].rift = true
  self:registry()[self.tab] = self
  self:install_keys()
  self:install_autocmds()
  local hintbar = require("rift.hintbar")
  hintbar.attach(self.tab, function()
    return hintbar.format(self:hint_keys())
  end)
  require("rift.headerbar").attach(self.tab, function()
    return { adapter = self.adapter, on = self.kind, crumb = self:crumb() }
  end)
  -- The branches view has its own output pane under the list.
  if not self.horizontal then
    require("rift.drawer").restore(self.adapter.root)
  end
end

--- The hint bar's keys: winbar_keys with ? first, so a narrow bar keeps it.
function Screen:hint_keys()
  local list, help = {}, nil
  for _, kv in ipairs(self:winbar_keys()) do
    if kv[1] == "?" then
      help = kv
    else
      list[#list + 1] = kv
    end
  end
  if help then
    table.insert(list, 1, help)
  end
  return list
end

function Screen:run(name)
  local a = self.actions[name]
  if not a then
    return util.warn("unknown " .. self.kind .. " action " .. tostring(name))
  end
  a[2](self)
end

function Screen:install_keys()
  for lhs, action in pairs(config.options.keymaps[self.kind] or {}) do
    if action then
      vim.keymap.set("n", lhs, function()
        self:run(action)
      end, { buffer = self.buf, nowait = true, silent = true, desc = "rift " .. self.kind .. ": " .. action })
    end
  end
  for lhs, fn in pairs(self:side_keys()) do
    vim.keymap.set("n", lhs, fn, { buffer = self.sbuf, nowait = true, silent = true })
  end
  if self.obuf then
    for lhs, fn in pairs(self.output_keys and self:output_keys() or self:side_keys()) do
      vim.keymap.set("n", lhs, fn, { buffer = self.obuf, nowait = true, silent = true })
    end
  end
end

function Screen:side_keys()
  return {
    q = function()
      self:close()
    end,
    ["?"] = function()
      self:help()
    end,
  }
end

function Screen:install_autocmds()
  self.augroup = api.nvim_create_augroup("rift_" .. self.kind .. "_" .. self.tab, { clear = true })
  local moved = util.debounce(40, function()
    if self:valid() then
      self:on_cursor()
    end
  end)
  api.nvim_create_autocmd("CursorMoved", {
    group = self.augroup,
    buffer = self.buf,
    callback = function()
      moved()
    end,
  })
  api.nvim_create_autocmd("TabEnter", {
    group = self.augroup,
    callback = function()
      if api.nvim_get_current_tabpage() == self.tab and self:valid() then
        self:refresh()
      end
    end,
  })
  if self.horizontal then
    api.nvim_create_autocmd("VimResized", {
      group = self.augroup,
      callback = function()
        if api.nvim_get_current_tabpage() == self.tab and self:valid() then
          self:arrange()
          self:on_cursor()
        end
      end,
    })
  end
  api.nvim_create_autocmd("WinClosed", {
    group = self.augroup,
    callback = function(ev)
      local win = tonumber(ev.match)
      if self.horizontal and win == self.swin then
        -- The side pane beside the output can go; the list and the output stay.
        if not self.arranging then
          self.swin = nil
        end
        return
      end
      if (win == self.win or win == self.swin or (win and win == self.owin)) and not self.closing then
        vim.schedule(function()
          self:close()
        end)
      end
    end,
  })
end

-- Data and rendering ------------------------------------------------------------------

--- Reload (in the background) and render. opts: { focus? = fn(item) -> bool }
function Screen:refresh(opts)
  if not self:valid() then
    return
  end
  self.gen = self.gen + 1
  local gen = self.gen
  util.spawn(function()
    local ok, err = pcall(self.load, self)
    if gen ~= self.gen or not self:valid() then
      return
    end
    self.error = not ok and tostring(err) or nil
    self.loaded = true
    self:render()
    if opts and opts.focus then
      self:focus(opts.focus)
    end
    self:on_cursor()
  end)
end

--- Columns the list has for text, as of the render under way.
function Screen:list_width()
  return self.text_w or ui.text_width(self.win)
end

--- After a render: did the line numbers widen (the list passed 999 rows, say)?
--- Then the rows were fitted to a wider list than there now is.
function Screen:gutter_changed()
  return self.numbers and ui.text_width(self.win) ~= self.text_w
end

function Screen:render(again)
  if not (self.buf and api.nvim_buf_is_valid(self.buf)) then
    return
  end
  self.text_w = ui.text_width(self.win)
  local b = panel.builder()
  if self.error then
    b:add({ { " " }, { self.error, "DiagnosticError" } })
  elseif not self.loaded then
    b:add({ { " " }, { "Loading…", "RiftDim" } })
  else
    self:render_list(b)
  end
  -- Keep the cursor on the same item across renders.
  local keep = self:item_at()
  panel.write(self.buf, b, panel.ns)
  self.line_map = b.map
  if keep and keep.id then
    self:focus(function(it)
      return it.id == keep.id
    end)
  elseif self.loaded and (not self.placed or not keep) then
    -- First load, or the cursor sits on no item (say the list was empty):
    -- go to the current row, else the first one.
    local moved = self:focus(function(it)
      return it.ref and it.ref.head or it.row and it.row.current
    end) or self:focus(function(it)
      return it.kind ~= "section"
    end)
    if moved and self.placed then
      self:on_cursor()
    end
  end
  self.placed = self.placed or self.loaded
  self:set_winbar()
  if not again and self:gutter_changed() then
    return self:render(true)
  end
end

function Screen:set_winbar()
  if not api.nvim_win_is_valid(self.win) then
    return
  end
  -- The header bar says where you are; the keys are in the hint bar.
  vim.wo[self.win].winbar = ""
  require("rift.hintbar").update(self.tab)
  require("rift.headerbar").update(self.tab)
end

--- What the header bar adds after the views' names (a mode you're in), if anything.
function Screen:crumb()
  return nil
end

--- Fit right-aligned chunks after `chunks` in the list window: shorten the
--- last right chunk, then drop chunks from the front, so they never overlap.
function Screen:fit(chunks, right)
  local width = self:list_width()
  local used = 0
  for _, c in ipairs(chunks) do
    used = used + vim.fn.strdisplaywidth(c[1] or "")
  end
  local room = width - used - 3
  local function total()
    local n = 0
    for _, c in ipairs(right) do
      n = n + vim.fn.strdisplaywidth(c[1])
    end
    return n
  end
  local over = total() - room
  if over > 0 and #right > 0 then
    local last = right[#right]
    local keep = vim.fn.strchars(last[1]) - over - 2
    if keep >= 8 then
      last[1] = vim.fn.strcharpart(last[1], 0, keep) .. "… "
    else
      table.remove(right)
    end
  end
  while #right > 0 and total() > room do
    table.remove(right, 1)
  end
  return right
end

function Screen:item_at(lnum)
  if not api.nvim_win_is_valid(self.win) then
    return nil
  end
  lnum = lnum or api.nvim_win_get_cursor(self.win)[1]
  return self.line_map[lnum] or nil
end

--- Put the cursor on the first item for which `pred(item)` is true.
function Screen:focus(pred)
  for lnum = 1, #self.line_map do
    local it = self.line_map[lnum]
    if it and pred(it) then
      pcall(api.nvim_win_set_cursor, self.win, { lnum, 0 })
      return true
    end
  end
end

function Screen:on_cursor()
  if self.render_side then
    self:render_side()
  end
end

--- Write lines with { row, col_start, col_end, hl } marks into the side pane.
function Screen:set_side(lines, marks, ft)
  local buf = self.sbuf
  if not (buf and api.nvim_buf_is_valid(buf)) then
    return
  end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  if ft and vim.bo[buf].filetype ~= ft then
    vim.bo[buf].filetype = ft
  end
  api.nvim_buf_clear_namespace(buf, panel.ns, 0, -1)
  for _, m in ipairs(marks or {}) do
    pcall(api.nvim_buf_set_extmark, buf, panel.ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
end

function Screen:side_winbar(text)
  if self.swin and api.nvim_win_is_valid(self.swin) then
    vim.wo[self.swin].winbar = text
  end
end

--- Write lines with marks into the output pane (horizontal screens).
function Screen:set_output(lines, marks)
  local buf = self.obuf
  if not (buf and api.nvim_buf_is_valid(buf)) then
    return
  end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, panel.ns, 0, -1)
  for _, m in ipairs(marks or {}) do
    pcall(api.nvim_buf_set_extmark, buf, panel.ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
end

function Screen:output_winbar(text)
  if self.owin and api.nvim_win_is_valid(self.owin) then
    vim.wo[self.owin].winbar = text
  end
end

function Screen:toggle_section()
  local it = self:item_at()
  if it and it.section then
    self.collapsed[it.section] = not self.collapsed[it.section]
    self:render()
    self:focus(function(x)
      return x.kind == "section" and x.section == it.section
    end)
  end
end

function Screen:help()
  local actions = self.actions
  local groups = self.help_groups
  local a = self.adapter
  local titles = {
    branches = a.kind == "jj" and "bookmarks" or "branches",
    shelf = require("rift.util").shelf_name(a),
  }
  require("rift.help").open(nil, {
    title = titles[self.kind],
    groups = type(groups) == "function" and groups(self.adapter) or groups,
    scopes = { self.kind },
    adapter = self.adapter,
    describe = function(name)
      return actions[name] and actions[name][1] or name
    end,
  })
end

function Screen:cleanup()
  if self.cleaned then
    return
  end
  self.cleaned = true
  self.gen = self.gen + 1
  if self.unsubscribe then
    self.unsubscribe()
  end
  if self.augroup then
    pcall(api.nvim_del_augroup_by_id, self.augroup)
  end
  for _, buf in ipairs({ self.buf, self.sbuf, self.obuf }) do
    if buf and api.nvim_buf_is_valid(buf) then
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
  end
  self:registry()[self.tab] = nil
end

function Screen:close()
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

--- Ask for a line of text; `fn(text)` runs in a coroutine unless cancelled.
function M.input(prompt, default, fn)
  vim.ui.input({ prompt = prompt, default = default }, function(s)
    if s and vim.trim(s) ~= "" then
      util.spawn(fn, vim.trim(s))
    end
  end)
end

--- Pick one of `items`; `fn(item)` runs in a coroutine unless cancelled.
function M.choose(items, title, fn)
  require("rift.picker").select(items, { title = title, preview = false }, function(item)
    if item then
      util.spawn(fn, item)
    end
  end)
end

--- A keyed menu in a float. sections: { { title, rows = { { key, text, fn, note? } } } }.
--- Pressing a row's key (or <CR> on it) closes the menu and runs fn.
function M.menu(sections)
  local lines, marks, at = {}, {}, {}
  local width = 24
  for si, sec in ipairs(sections) do
    if si > 1 then
      lines[#lines + 1] = ""
    end
    lines[#lines + 1] = " " .. sec[1]
    marks[#marks + 1] = { #lines - 1, 1, #lines[#lines], "RiftHelpSection" }
    for _, r in ipairs(sec.rows) do
      local line = "   " .. r[1] .. string.rep(" ", math.max(1, 5 - vim.fn.strdisplaywidth(r[1]))) .. r[2]
      local note_col = #line
      if r[4] then
        line = line .. "  " .. r[4]
      end
      lines[#lines + 1] = line
      marks[#marks + 1] = { #lines - 1, 3, 3 + #r[1], "RiftHelpKey" }
      if r[4] then
        marks[#marks + 1] = { #lines - 1, note_col, #line, "RiftDim" }
      end
      at[#lines] = r
    end
  end
  for _, l in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(l) + 2)
  end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  local ns = api.nvim_create_namespace("rift_menu")
  for _, m in ipairs(marks) do
    api.nvim_buf_set_extmark(buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
  local win = api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = #lines,
    row = math.max(0, math.floor((vim.o.lines - #lines) / 2) - 1),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    footer = " q close ",
    footer_pos = "right",
    zindex = 60,
  })
  vim.wo[win].winhighlight = "Normal:RiftNormal,FloatBorder:RiftBorder,FloatTitle:RiftTitle"
  vim.wo[win].cursorline = true
  for l = 1, #lines do
    if at[l] then
      api.nvim_win_set_cursor(win, { l, 0 })
      break
    end
  end
  local function close()
    if api.nvim_win_is_valid(win) then
      api.nvim_win_close(win, true)
    end
  end
  local function run(r)
    close()
    vim.schedule(r[3])
  end
  local opts = { buffer = buf, nowait = true, silent = true }
  for _, r in pairs(at) do
    vim.keymap.set("n", r[1], function()
      run(r)
    end, opts)
  end
  vim.keymap.set("n", "<CR>", function()
    local r = at[api.nvim_win_get_cursor(win)[1]]
    if r then
      run(r)
    end
  end, opts)
  for _, lhs in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", lhs, close, opts)
  end
  api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true, callback = close })
  M.current_menu = { win = win, buf = buf, lines = lines }
  return win, buf
end

return M
