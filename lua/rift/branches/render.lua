-- The branches view's search and drawing: the list, the commits beside it and the
-- output log. Its methods are mixed into the Branches class in rift.branches.
local api = vim.api
local util = require("rift.util")
local screen = require("rift.screen")
local output = require("rift.output")
local remote = require("rift.remote")
local data = require("rift.branches.data")

local SEP, their_order = data.SEP, data.their_order
local PAGE = 100 -- rows a section shows before its "Show more" row

-- Methods rift.branches copies into its Branches class.
local Branches = {}

--- Every word of the query appears in the name (case-insensitive).
local function matcher(query)
  if not query or query == "" then
    return nil
  end
  local words = vim.split(query:lower(), "%s+", { trimempty = true })
  return function(r)
    local name = r.name:lower()
    for _, w in ipairs(words) do
      if not name:find(w, 1, true) then
        return false
      end
    end
    return true
  end
end

local function filter(list, match)
  if not match then
    return list
  end
  local out = {}
  for _, r in ipairs(list) do
    if match(r) then
      out[#out + 1] = r
    end
  end
  return out
end

function Branches:search()
  screen.input("Search branches: ", self.query, function(q)
    self.query = q
    self.limit = {}
    self:render()
    self:focus(function(it)
      return it.kind == "ref"
    end)
    self:on_cursor()
  end)
end

function Branches:clear_search()
  if self.query then
    self.query = nil
    self.limit = {}
    self:render()
  end
end

--- Show all remote branches (names only), or go back to just yours.
function Branches:widen()
  if self.adapter.kind == "jj" then
    -- jj: ask the remote for every bookmark name right now (no commits), and list them.
    local a = self.adapter
    return util.spawn(function()
      -- This refreshes every rift view, this one included.
      remote.refresh_names(a)
    end)
  end
  self.all = not self.all
  self.limit = {}
  self:refresh({
    focus = function(it)
      return it.kind == "section" and it.section and it.section:match("^remote:")
    end,
  })
end

local function trunc(s, n)
  s = s or ""
  if vim.fn.strchars(s) > n then
    return vim.fn.strcharpart(s, 0, n - 1) .. "…"
  end
  return s
end

local function right_of(r)
  if r.unfetched or (r.lazy and not r.dated) then
    return {}
  end
  local out = {}
  -- The change id it points at (jj), lined up on the right.
  if r.short and r.short ~= "" and r.kind ~= "tag" then
    out[#out + 1] = { r.short .. "  ", "RiftHash" }
  end
  if r.date and r.date ~= "" then
    out[#out + 1] = { r.date .. "  ", "RiftDim" }
  end
  out[#out + 1] = { trunc(r.subject or (r.conflict and "" or "(no description)"), 36) .. " ", r.subject and "RiftFile" or "RiftDim" }
  return out
end

local function ab(chunks, ahead, behind)
  if ahead and ahead > 0 then
    vim.list_extend(chunks, { { " " }, { "↑" .. ahead, "RiftAdded" } })
  end
  if behind and behind > 0 then
    vim.list_extend(chunks, { { " " }, { "↓" .. behind, "RiftRemoved" } })
  end
end

local function pad(text, width)
  return text .. string.rep(" ", math.max(0, width - vim.fn.strdisplaywidth(text)))
end

--- Cut the middle out of a long name so its start and end both show:
--- "nikhil/PLAT-482…streaming-api".
local function mid(s, n)
  local len = vim.fn.strchars(s)
  if len <= n then
    return s
  end
  local keep = n - 1
  local head = math.ceil(keep / 2)
  return vim.fn.strcharpart(s, 0, head) .. "…" .. vim.fn.strcharpart(s, len - (keep - head))
end

--- 77214 -> "77,214".
local function thousands(n)
  local s = tostring(n)
  local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
  return (out:gsub("^,", ""))
end

--- The name a row shows: a remote bookmark under "On <remote>" drops "@<remote>".
local function shown_name(r)
  if r.kind == "remote" and r.remote then
    local short = r.name:match("^(.*)@" .. vim.pesc(r.remote) .. "$")
    if short and short ~= "" then
      return short
    end
  end
  return r.name
end

-- The sync column is this wide at least, so the columns after it line up.
local SYNC_W = 7

--- A bookmark's sync with its remote, short: ✓ / ↑1 / ↓2 / ↑1 ↓2 / local. The
--- remote is named only when it isn't origin.
local function jj_sync(r)
  if r.kind == "remote" then
    -- Lighter when not fetched; ↓ when origin has moved on since you fetched it.
    return r.behind_origin and { { "↓", "RiftRemoved" } } or {}
  end
  if r.conflict then
    return { { "conflict", "RiftStatusX" } }
  elseif not r.present then
    return { { "deleted", "RiftDim" } }
  elseif r.upstream then
    local rem = r.upstream:match("@([^@]+)$") or "origin"
    local out = rem ~= "origin" and { { rem .. " ", "RiftDim" } } or {}
    if (r.ahead or 0) == 0 and (r.behind or 0) == 0 then
      out[#out + 1] = { "✓", "RiftAdded" }
    end
    if (r.ahead or 0) > 0 then
      out[#out + 1] = { "↑" .. r.ahead, "RiftAdded" }
    end
    if (r.behind or 0) > 0 then
      out[#out + 1] = { ((r.ahead or 0) > 0 and " " or "") .. "↓" .. r.behind, "RiftRemoved" }
    end
    return out
  elseif r.untracked_remote then
    return { { "untracked", "RiftDim" } }
  end
  return { { "local", "RiftDim" } }
end

local function width_of(chunks)
  local n = 0
  for _, c in ipairs(chunks) do
    n = n + vim.fn.strdisplaywidth(c[1])
  end
  return n
end

local function any_theirs(groups)
  for _, g in ipairs(groups) do
    for _, r in ipairs(g.list) do
      if not r.tracked and not r.local_name then
        return true
      end
    end
  end
  return false
end

--- jj: one row in columns: name, sync, change id, age, description.
function Branches:jj_row(b, r)
  local chunks = { r.head and { "▎", "RiftAccent" } or { " " } }
  local icon = r.kind == "local" and "⎇" or "⇡"
  local name_hl = r.head and "RiftStrong" or r.unfetched and "RiftUnfetched" or "RiftRev"
  vim.list_extend(chunks, { { icon .. " ", r.unfetched and "RiftUnfetched" or "RiftKey" }, { pad(mid(shown_name(r), self.name_w or 24), self.name_w or 0), name_hl }, { "  " } })
  local sync = jj_sync(r)
  vim.list_extend(chunks, sync)
  chunks[#chunks + 1] = { string.rep(" ", math.max(0, (self.sync_w or 0) - width_of(sync))) .. "  " }
  if not r.unfetched and not (r.lazy and not r.dated) then
    vim.list_extend(chunks, { { pad(r.short or "", 8), "RiftHash" }, { "  " }, { pad(r.date or "", 4), "RiftDim" }, { "  " } })
    local room = (api.nvim_win_is_valid(self.win) and api.nvim_win_get_width(self.win) or 80) - width_of(chunks) - 1
    if room >= 8 then
      chunks[#chunks + 1] = { trunc(r.subject or (r.conflict and "" or "(no description)"), room), r.subject and "RiftFile" or "RiftDim" }
    end
  end
  b:add(chunks, { kind = "ref", id = r.kind .. ":" .. r.full, ref = r })
end

function Branches:row(b, r)
  local a = self.adapter
  if a.kind == "jj" and r.kind ~= "tag" then
    return self:jj_row(b, r)
  end
  local chunks = { r.head and { "▎", "RiftAccent" } or { " " } }
  local icon = r.kind == "local" and "⎇" or r.kind == "tag" and "◆" or "⇡"
  -- A remote branch known only by name (not fetched) is drawn lighter.
  local name_hl = r.head and "RiftStrong" or r.unfetched and "RiftUnfetched" or "RiftRev"
  vim.list_extend(chunks, { { icon .. " ", r.unfetched and "RiftUnfetched" or "RiftKey" }, { r.name, name_hl }, { "  " } })
  if r.kind == "local" then
    if r.conflict then
      chunks[#chunks + 1] = { "conflict", "RiftStatusX" }
    elseif not r.present and a.kind == "jj" then
      chunks[#chunks + 1] = { "deleted · push to delete it on the remote", "RiftDim" }
    elseif r.gone then
      chunks[#chunks + 1] = { "→ " .. r.upstream .. " gone", "RiftDim" }
    elseif r.upstream then
      chunks[#chunks + 1] = { "→ " .. r.upstream, "RiftDim" }
      ab(chunks, r.ahead, r.behind)
    elseif r.untracked_remote then
      chunks[#chunks + 1] = { r.untracked_remote .. " not tracked", "RiftDim" }
    else
      chunks[#chunks + 1] = { a.kind == "jj" and "not on a remote" or "no upstream", "RiftDim" }
    end
  elseif r.kind == "remote" then
    if r.unfetched then
      -- Nothing here: its lighter name says it isn't fetched.
    elseif a.kind == "jj" then
      -- Tracked ones sit under "Tracked on <remote>" already.
      if not r.tracked then
        chunks[#chunks + 1] = { "not tracked", "RiftDim" }
      end
    elseif r.local_name then
      chunks[#chunks + 1] = { "← " .. r.local_name, "RiftDim" }
    end
    if r.trunk then
      chunks[#chunks + 1] = { (#chunks > 4 and " · " or "") .. "trunk", "RiftDim" }
    end
    if r.behind_origin then
      vim.list_extend(chunks, { { " " }, { "↓", "RiftRemoved" } })
    end
  end
  b:add(chunks, { kind = "ref", id = r.kind .. ":" .. r.full, ref = r }, { right = self:fit(chunks, right_of(r)) })
end

function Branches:section(b, key, title, count, extra, hint)
  local open = not self.collapsed[key]
  local chunks = { { " " }, { open and "▾" or "▸", "RiftChevron" }, { " " }, { title, "RiftHelpSection" } }
  if extra then
    chunks[#chunks + 1] = { " " .. extra, "RiftDim" }
  end
  if count then
    chunks[#chunks + 1] = { " " .. count, "RiftDim" }
  end
  if hint then
    chunks[#chunks + 1] = { "  " .. hint, "RiftDim" }
  end
  b:add(chunks, { kind = "section", section = key, id = "section:" .. key })
  return open
end

--- Rows of one section, a page at a time, with a "Show more" row after them.
function Branches:rows(b, key, list)
  local limit = self.limit[key] or PAGE
  for i = 1, math.min(#list, limit) do
    local r = list[i]
    if r.lazy and not r.dating then
      r.dating = true
      self.undated[#self.undated + 1] = r
    end
    if r.behind_origin == nil and not r.checking and self:origin_tip(r) then
      r.checking = true
      self.unchecked[#self.unchecked + 1] = r
    end
    self:row(b, r)
  end
  if #list > limit then
    b:add({ { "   " }, { "Show more", "RiftKey" }, { "  ⏎ · / searches them all", "RiftDim" } }, { kind = "more", section = key, id = "more:" .. key })
  end
end

function Branches:render_list(b)
  local d = self.data
  local a = self.adapter
  self.limit = self.limit or {}
  self.undated = {}
  self.unchecked = {}
  local match = matcher(self.query)
  -- What each section shows: what's loaded, narrowed to the search.
  local locals = filter(d.locals, match)
  local found = #locals
  local groups = {}
  for _, g in ipairs(a.kind == "jj" and d.theirs and d.remotes or {}) do
    -- jj: each remote's "On <remote>" rows, sorted when they loaded.
    local theirs = filter(d.theirs[g.name] or {}, match)
    found = found + #theirs
    groups[#groups + 1] = { name = g.name, list = theirs, theirs = theirs }
  end
  for _, g in ipairs(a.kind == "jj" and d.theirs and {} or d.remotes) do
    local list = filter(g.refs, match)
    local extra = d.all and d.all[g.name]
    if extra then
      list = vim.list_slice(list, 1)
      for _, r in ipairs(extra) do
        if not d.shown[r.full] and (not match or match(r)) then
          list[#list + 1] = r
        end
      end
    end
    found = found + #list
    groups[#groups + 1] = { name = g.name, list = list }
  end
  local tags = filter(d.tags, match)
  found = found + #tags
  if match then
    b:add({ { " " }, { "/", "RiftKey" }, { " " .. self.query, "RiftStrong" }, { "  ⎋ clears", "RiftDim" } })
    if found == 0 then
      b:add({ { " " }, { a.kind == "jj" and "Nothing matches · W refreshes the names on the remote" or d.all and "Nothing matches" or "Nothing you have matches · Show all remote searches every remote branch", "RiftDim" } })
    end
    b:blank()
  end
  local any = false -- a section is above, so the next one gets a blank line
  if a.kind == "jj" then
    -- Column widths for the rows: the longest name shown, up to 30% of the
    -- window (longer ones lose their middle), and the sync text.
    local width = api.nvim_win_is_valid(self.win) and api.nvim_win_get_width(self.win) or 80
    local cap = math.max(24, math.floor(width * 0.30))
    self.name_w, self.sync_w = 0, SYNC_W
    -- Tens of thousands of remote names: a name no longer in bytes than the widest
    -- so far can't be wider, so only the others are measured.
    local function measure(list)
      for _, r in ipairs(list) do
        if #r.name > self.name_w and self.name_w < cap then
          self.name_w = math.min(cap, math.max(self.name_w, vim.fn.strdisplaywidth(shown_name(r))))
        end
        if r.kind ~= "remote" then -- a remote row's sync is "↓" or nothing
          self.sync_w = math.max(self.sync_w, width_of(jj_sync(r)))
        end
      end
    end
    measure(locals)
    for _, g in ipairs(groups) do
      measure(g.theirs or vim.tbl_filter(function(r)
        return not r.tracked and not r.local_name
      end, g.list))
    end
  end
  if not match or #locals > 0 then
    any = true
    if self:section(b, "local", a.kind == "jj" and "Bookmarks" or "Local", #locals) then
      self:rows(b, "local", locals)
      if #d.locals == 0 then
        b:add({ { "   " }, { a.kind == "jj" and "no bookmarks yet · n makes one at @" or "no branches", "RiftDim" } })
      end
    end
  end
  if a.kind == "jj" then
    -- jj: a tracked remote bookmark is its local one (that row shows how they compare).
    -- The rest of origin's bookmarks, the ones with no bookmark of yours, get their own
    -- section: fetched ones first, then the names W last saw (lighter).
    for _, g in ipairs(groups) do
      local theirs = g.theirs
      if not theirs then
        theirs = vim.tbl_filter(function(r)
          return not r.tracked and not r.local_name
        end, g.list)
        table.sort(theirs, their_order)
      end
      if #theirs > 0 then
        if any then
          b:blank()
        end
        any = true
        local key = "untracked:" .. g.name
        local fetched = 0
        for _, r in ipairs(theirs) do
          if not r.unfetched then
            fetched = fetched + 1
          end
        end
        local count = thousands(#theirs) .. ((fetched > 0 and fetched < #theirs) and (" · " .. thousands(fetched) .. " fetched") or "")
        if self:section(b, key, "On " .. g.name, count, nil, "f fetches · t makes it yours · W refreshes the names") then
          self:rows(b, key, theirs)
        end
      end
    end
    if d.has_remotes and not any_theirs(groups) then
      b:blank()
      b:add({ { "   " }, { "W", "RiftKey" }, { " lists the bookmarks on the remote (names only)", "RiftDim" } }, { kind = "expand", id = "expand" })
    end
  else
    for _, g in ipairs(groups) do
      if #g.list > 0 then
        if any then
          b:blank()
        end
        any = true
        local key = "remote:" .. g.name
        if self:section(b, key, "Remote", #g.list, g.name) then
          self:rows(b, key, g.list)
        end
      end
    end
    if not d.all and d.has_remotes then
      b:blank()
      b:add({ { "   " }, { "Show all remote", "RiftKey" } }, { kind = "expand", id = "expand" })
    end
  end
  if #tags > 0 then
    b:blank()
    if self.collapsed.tags == nil then
      self.collapsed.tags = true
    end
    if self:section(b, "tags", "Tags", #tags) then
      self:rows(b, "tags", tags)
    end
  end
  if #self.undated > 0 then
    self:fill_dates(self.undated)
  end
  if #self.unchecked > 0 then
    self:check_behind(self.unchecked)
  end
end

function Branches:winbar_keys()
  if self.adapter.kind == "jj" then
    return { { "⏎", "new on it" }, { "f", "fetch it" }, { "t", "track / make yours" }, { "W", "refresh names" }, { "P", "push" }, { "F", "fetch" }, { "n", "new" }, { "/", "search" }, { "?", "keys" } }
  end
  return { { "⏎", "checkout" }, { "n", "new" }, { "D", "delete" }, { "P", "push" }, { "f", "fetch it" }, { "F", "fetch" }, { "/", "search" }, { "?", "keys" } }
end

-- Under the list: the selected branch's latest commits (on a wide window) beside
-- the output log.

local function side_line(lines, marks, chunks)
  local text, col = {}, 0
  for _, c in ipairs(chunks) do
    local s = c[1] or ""
    text[#text + 1] = s
    if c[2] and s ~= "" then
      marks[#marks + 1] = { #lines, col, col + #s, c[2] }
    end
    col = col + #s
  end
  lines[#lines + 1] = table.concat(text)
end

function Branches:commits_of(r)
  if not self:ensure_id(r) then
    return {}
  end
  local key = r.id
  self.commit_cache = self.commit_cache or {}
  if self.commit_cache[key] then
    return self.commit_cache[key]
  end
  local a = self.adapter
  local list = {}
  if a.kind == "jj" then
    local res = a:run({ "log", "--no-graph", "-n", "6", "-r", "::" .. r.id .. " ~ root()", "-T", 'change_id.short(8) ++ "\\x1f" ++ description.first_line() ++ "\\n"' })
    for _, l in ipairs(util.lines(res.stdout)) do
      local short, subject = unpack(vim.split(l, SEP, { plain = true }))
      list[#list + 1] = { short = short, subject = subject }
    end
  else
    local res = a:run({ "log", "-6", "--format=%h%x1f%s", r.id })
    for _, l in ipairs(util.lines(res.stdout)) do
      local short, subject = unpack(vim.split(l, SEP, { plain = true }))
      list[#list + 1] = { short = short, subject = subject }
    end
  end
  self.commit_cache[key] = list
  return list
end

function Branches:render_side()
  self:render_output()
  if not self:side_visible() then
    return
  end
  local it = self:item_at()
  local r = it and it.kind == "ref" and it.ref or nil
  local gen = self.gen
  util.spawn(function()
    local commits = r and self:commits_of(r) or {}
    if gen ~= self.gen or not self:valid() then
      return
    end
    local lines, marks = {}, {}
    if r then
      if r.unfetched then
        side_line(lines, marks, { { "  " }, { "not fetched yet · f fetches it", "RiftDim" } })
      elseif r.behind_origin then
        side_line(lines, marks, { { "  " }, { "↓", "RiftRemoved" }, { " " .. r.remote .. " has newer commits · f fetches them", "RiftDim" } })
      end
      for _, c in ipairs(commits) do
        side_line(lines, marks, { { "  " }, { c.short, "RiftHash" }, { " " }, { c.subject ~= "" and c.subject or "(no description)", c.subject ~= "" and "RiftFile" or "RiftDim" } })
      end
    else
      side_line(lines, marks, { { "  " }, { "pick a branch to see its latest commits", "RiftDim" } })
    end
    self:set_side(lines, marks)
    local name = r and util.sl_escape(r.name) or "commits"
    self:side_winbar("%#RiftWinbarRev# " .. name .. " %#RiftWinbarSep#│ %#RiftWinbarPath#latest commits")
  end)
end

--- The output pane under the list: every push, fetch and pull, newest first.
function Branches:render_output()
  if not self:valid() then
    return
  end
  local lines, marks, map = {}, {}, {}
  local list = output.list(self.adapter.root)
  if #list == 0 then
    side_line(lines, marks, { { "  " }, { "push, fetch and pull results land here", "RiftDim" } })
  end
  for i = #list, 1, -1 do
    local e = list[i]
    local mark = e.running and { output.spinner(), "RiftAccent" } or e.ok and { "✓", "RiftAdded" } or { "✗", "RiftRemoved" }
    local chunks = { { "  " }, { e.time, "RiftDim" }, { " " }, mark, { " " }, { e.label, "RiftFile" } }
    if e.note then
      chunks[#chunks + 1] = { " · " .. e.note, "RiftDim" }
    elseif e.running then
      chunks[#chunks + 1] = { " · running", "RiftDim" }
    end
    local took = output.elapsed(e)
    if took then
      chunks[#chunks + 1] = { " · " .. took, "RiftDim" }
    end
    side_line(lines, marks, chunks)
    map[#lines] = e
    -- The command itself, under its result.
    side_line(lines, marks, { { "         " }, { "$ " .. e.cmd, "RiftDim" } })
    map[#lines] = e
  end
  self.out_map = map
  self:set_output(lines, marks)
  local running = output.running(self.adapter.root)
  local now = ""
  if running then
    local took = output.elapsed(running)
    now = "%#RiftAccent#" .. output.spinner() .. " %#RiftWinbarPath#" .. util.sl_escape(running.label) .. (took and (" · " .. took) or "")
  end
  self:output_winbar("%#RiftWinbarRev# output %#RiftWinbarSep#│ " .. now .. "%=%#RiftKey#⏎%#RiftDim# full output  %#RiftKey#O%#RiftDim# go here ")
end

function Branches:output_keys()
  local keys = screen.Screen.side_keys(self)
  keys["<CR>"] = function()
    local e = self.out_map and self.out_map[api.nvim_win_get_cursor(self.owin)[1]]
    if e then
      output.show(e)
    end
  end
  return keys
end

return {
  methods = Branches,
  PAGE = PAGE,
}
