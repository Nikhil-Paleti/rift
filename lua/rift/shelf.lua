-- View 4. git: your stashes, with the selected one's diff on the right.
-- jj needs no stash (every change is already a commit), so here it is the
-- operation log: what each jj command did, with undo and restore.
local api = vim.api
local util = require("rift.util")
local ops = require("rift.ops")
local screen = require("rift.screen")

local M = {}

local Shelf = setmetatable({}, { __index = screen.Screen })
Shelf.__index = Shelf
Shelf.kind = "shelf"
Shelf.side_ft = "diff"

local SEP = "\31"
local OP_LIMIT = 200

local function after()
  ops.refresh_all()
end

local function fail(what, res)
  util.fail(what, res)
  return false
end

-- Data -----------------------------------------------------------------------------

function Shelf:load()
  local a = self.adapter
  self.preview_cache = {}
  local rows = {}
  if a.kind == "jj" then
    local t = table.concat({ "id.short(12)", "id", "time.end().ago()", "description.first_line()", "current_operation" }, ' ++ "\\x1f" ++ ') .. ' ++ "\\n"'
    local res = a:run({ "op", "log", "--no-graph", "-n", tostring(OP_LIMIT), "-T", t })
    if res.code ~= 0 then
      error(util.first_line(res.stderr))
    end
    for _, l in ipairs(util.lines(res.stdout)) do
      local short, id, date, desc, current = unpack(vim.split(l, SEP, { plain = true }))
      if id and id ~= "" and not id:match("^0+$") then
        desc = (desc or ""):gsub("(" .. string.rep("%x", 12) .. ")%x+", "%1")
        rows[#rows + 1] = { kind = "op", short = short, id = id, date = util.short_ago(date), subject = desc, current = current == "true" }
      end
    end
  else
    local res = a:run({ "stash", "list", "--format=%gd%x1f%H%x1f%cr%x1f%gs" })
    if res.code ~= 0 then
      error(util.first_line(res.stderr))
    end
    for _, l in ipairs(util.lines(res.stdout)) do
      local ref, id, date, subject = unpack(vim.split(l, SEP, { plain = true }))
      if id and id ~= "" then
        rows[#rows + 1] = { kind = "stash", ref = ref, id = id, short = id:sub(1, 7), date = util.short_ago(date), subject = (subject or ""):gsub("^On [^:]+: ", ""):gsub("^WIP on [^:]+: ", "WIP: ") }
      end
    end
  end
  self.rows = rows
end

-- Rendering -----------------------------------------------------------------------------

function Shelf:render_list(b)
  local a = self.adapter
  if a.kind == "jj" then
    b:add({ { " " }, { "Operations", "RiftHelpSection" }, { " " .. #self.rows .. (#self.rows >= OP_LIMIT and "+" or ""), "RiftDim" } })
    local width = api.nvim_win_is_valid(self.win) and api.nvim_win_get_width(self.win) or 80
    for _, r in ipairs(self.rows) do
      local room = math.max(16, width - 14 - (r.current and 9 or 0) - vim.fn.strdisplaywidth(r.date or "") - 6)
      local subject = r.subject or ""
      if vim.fn.strchars(subject) > room then
        subject = vim.fn.strcharpart(subject, 0, room - 1) .. "…"
      end
      local chunks = { r.current and { "▎", "RiftAccent" } or { " " }, { r.short, r.current and "RiftStrong" or "RiftHash" }, { " " }, { subject, "RiftFile" } }
      if r.current then
        vim.list_extend(chunks, { { "  " }, { "current", "RiftAccent" } })
      end
      b:add(chunks, { kind = "row", id = r.id, row = r }, { right = self:fit(chunks, { { (r.date or "") .. " ", "RiftDim" } }) })
    end
    return
  end
  b:add({ { " " }, { "Stashes", "RiftHelpSection" }, { " " .. #self.rows, "RiftDim" } })
  if #self.rows == 0 then
    b:add({ { "   " }, { "nothing stashed · z stashes your changes", "RiftDim" } })
  end
  for _, r in ipairs(self.rows) do
    local chunks = { { " " }, { r.ref, "RiftRev" }, { "  " }, { r.subject ~= "" and r.subject or "(no message)", "RiftFile" } }
    b:add(chunks, { kind = "row", id = r.id, row = r }, { right = self:fit(chunks, { { (r.date or "") .. " ", "RiftDim" } }) })
  end
end

function Shelf:winbar_keys()
  if self.adapter.kind == "jj" then
    return { { "u", "undo" }, { "r", "restore to here" }, { "?", "keys" } }
  end
  return { { "⏎", "diff" }, { "a", "apply" }, { "p", "pop" }, { "D", "drop" }, { "z", "stash" }, { "?", "keys" } }
end

function Shelf:selected()
  local it = self:item_at()
  return it and it.kind == "row" and it.row or nil
end

function Shelf:render_side()
  local r = self:selected()
  local a = self.adapter
  if not r then
    self:set_side({}, {})
    return self:side_winbar("")
  end
  local gen = self.gen
  util.spawn(function()
    local lines = self.preview_cache[r.id]
    if not lines then
      local res
      if a.kind == "jj" then
        res = a:run({ "op", "show", r.id, "--no-graph", "--summary" })
      else
        res = a:run({ "stash", "show", "--include-untracked", "--stat", "--patch", r.id })
        if res.code ~= 0 then
          res = a:run({ "stash", "show", "--stat", "--patch", r.id })
        end
      end
      lines = util.lines(res.code == 0 and res.stdout or res.stderr)
      self.preview_cache[r.id] = lines
    end
    if gen ~= self.gen or not self:valid() or self:selected() ~= r then
      return
    end
    self:set_side(lines, {}, a.kind == "jj" and "riftshelfside" or "diff")
    self:side_winbar("%#RiftWinbarRev# " .. (a.kind == "jj" and ("op " .. r.short) or r.ref) .. " %#RiftWinbarSep#│ %#RiftWinbarPath#" .. util.sl_escape(r.subject or ""))
  end)
end

-- Actions ---------------------------------------------------------------------------------

--- Stash your changes (git), asking for a message. Used by the status view too.
function M.stash(a, opts)
  opts = opts or {}
  if a.kind == "jj" then
    return util.notify("jj needs no stash: n starts a new change and keeps this one as it is")
  end
  vim.ui.input({ prompt = opts.staged and "Stash the staged changes as: " or "Stash your changes as: " }, function(msg)
    if msg == nil then
      return
    end
    util.spawn(function()
      local args = { "stash", "push" }
      if opts.staged then
        args[#args + 1] = "--staged"
      else
        args[#args + 1] = "--include-untracked"
      end
      if vim.trim(msg) ~= "" then
        vim.list_extend(args, { "-m", vim.trim(msg) })
      end
      local res = a:run(args)
      if res.code ~= 0 then
        return fail("couldn't stash", res)
      end
      if res.stdout:find("No local changes to save") then
        return util.notify("nothing to stash")
      end
      util.notify("stashed your changes · 4 lists stashes, p pops it back")
      after()
    end)
  end)
end

function Shelf:apply(pop)
  local r = self:selected()
  if not r then
    return
  end
  local a = self.adapter
  util.spawn(function()
    -- The ref, not the id: `stash pop` needs a stash entry to drop.
    local res = a:run({ "stash", pop and "pop" or "apply", r.ref })
    if res.code ~= 0 then
      if (res.stdout .. res.stderr):find("CONFLICT") then
        util.warn(("%s didn't apply cleanly: resolve the conflicts in the status view%s"):format(r.ref, pop and "; the stash is kept" or ""))
        return after()
      end
      return fail("couldn't " .. (pop and "pop " or "apply ") .. r.ref, res)
    end
    util.notify((pop and "popped " or "applied ") .. r.ref .. (pop and "" or " · it stays in the list"))
    after()
  end)
end

function Shelf:drop()
  local r = self:selected()
  if not r then
    return
  end
  local a = self.adapter
  util.spawn(function()
    if not ops.confirm(("Drop %s (%s)? It's commit %s, which git keeps for a while if you need it back."):format(r.ref, r.subject, r.short)) then
      return
    end
    local res = a:run({ "stash", "drop", r.ref })
    if res.code ~= 0 then
      return fail("couldn't drop " .. r.ref, res)
    end
    util.notify(("dropped %s (was %s)"):format(r.ref, r.short))
    after()
  end)
end

function Shelf:open()
  local r = self:selected()
  if not r then
    return
  end
  if self.adapter.kind == "jj" then
    return api.nvim_set_current_win(self.swin)
  end
  require("rift").open({ kind = "range", left = r.id .. "^1", right = r.id, merge_base = false }, { adapter = self.adapter })
end

function Shelf:restore()
  local r = self:selected()
  if not r then
    return
  end
  if r.current then
    return util.notify("the repo is already at this operation")
  end
  local a = self.adapter
  util.spawn(function()
    if not ops.confirm(("Restore the repo to how it was after op %s (%s)? Later operations stay in the log, so u undoes this."):format(r.short, r.subject)) then
      return
    end
    local res = a:run({ "op", "restore", r.id }, true)
    if res.code ~= 0 then
      return fail("couldn't restore op " .. r.short, res)
    end
    util.notify("restored to op " .. r.short)
    after()
  end)
end

function Shelf:copy()
  local r = self:selected()
  if r then
    vim.fn.setreg("+", r.id)
    vim.fn.setreg('"', r.id)
    util.notify("copied " .. r.short)
  end
end

local function git_only(fn)
  return function(s)
    if s.adapter.kind == "jj" then
      return util.notify("jj needs no stash: this is the op log · u undoes, r restores")
    end
    fn(s)
  end
end

Shelf.actions = {
  open = {
    function(a)
      return a and a.kind == "jj" and "focus the operation's details" or "open the stash's diff"
    end,
    function(s) s:open() end,
  },
  apply = { "apply the stash and keep it", git_only(function(s) s:apply(false) end) },
  pop = { "apply the stash and drop it", git_only(function(s) s:apply(true) end) },
  drop = { "drop the stash (asks first)", git_only(function(s) s:drop() end) },
  stash = { "stash your changes (with untracked files)", function(s) M.stash(s.adapter) end },
  stash_staged = { "stash only what's staged", git_only(function(s) M.stash(s.adapter, { staged = true }) end) },
  restore = { "restore the repo to this operation", function(s) if s.adapter.kind == "jj" then s:restore() end end },
  undo = { "undo the last operation", function(s) ops.undo(s.adapter) end },
  copy = { "copy the id", function(s) s:copy() end },
  status = { "status view", function(s) screen.go("status", s.adapter) end },
  log = { "commit graph", function(s) screen.go("log", s.adapter) end },
  branches = { "branches", function(s) screen.go("branches", s.adapter) end },
  refresh = { "refresh", function(s) s:refresh() end },
  output = { "show or hide what rift ran", function(s) require("rift.drawer").toggle(s.adapter.root) end },
  close = { "close", function(s) s:close() end },
  help = { "this help", function(s) s:help() end },
}

local VIEW_KEYS = { "View", { "copy", "status", "log", "branches", "refresh", "output", "close", "help" } }

--- Only the keys that work here: the stash's in git, the op log's in jj.
function Shelf.help_groups(a)
  if a and a.kind == "jj" then
    return { { "Op log", { "open", "restore", "undo" } }, VIEW_KEYS }
  end
  return { { "Stash", { "open", "apply", "pop", "drop", "stash", "stash_staged" } }, VIEW_KEYS }
end

--- Open the stash list (git) or the op log (jj). opts: { adapter? }
function M.open(opts)
  opts = opts or {}
  local a = opts.adapter or require("rift")._detect(opts)
  if not a then
    return
  end
  local s = screen.new(Shelf, a)
  s.title = util.shelf_name(a)
  s:create_layout()
  s:render()
  s:refresh()
  return s
end

M.Shelf = Shelf

return M
