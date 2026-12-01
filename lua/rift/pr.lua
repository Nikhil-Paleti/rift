-- PR review: open a GitHub PR in the compare view and see its review threads
-- inline, jumping from one to the next. GitHub is reached through the
-- gh CLI (see rift.gh), on the host the repo's own remote points at.
--
-- The PR is a spec like any other ({ kind = "range", left = base, right =
-- head, merge_base = true }) with the PR state riding along as `spec.pr`, so
-- files, ]r commit stepping and m work as usual. The PR's commits are read
-- with git even in a jj repo (jj can't see commits fetched outside it), so a
-- PR needs the repo's .git: jj repos must be colocated.
local api = vim.api
local util = require("rift.util")
local config = require("rift.config")
local gh = require("rift.gh")

local M = {}

local ns = api.nvim_create_namespace("rift_pr")
M.ns = ns

--- The PR shown in view `v`, if any.
function M.state(v)
  return v and v.mode == "files" and v.spec and v.spec.pr or nil
end

--- The PR, when the view shows its whole diff (the only diff comments fit).
local function reviewing(v)
  local st = M.state(v)
  if not st then
    return nil, "not in a PR"
  end
  if v.steps and v.steps.index then
    return nil, "comments go on the whole PR: ⌫ goes back to it"
  end
  if not (v.resolved and v.resolved.right == st.head) then
    return nil, "the PR is still loading"
  end
  return st
end

--- Keep the view on the git adapter while it shows a PR, and on yours
--- (git or jj) otherwise. Called whenever a view loads or opens a file.
function M.sync_adapter(v)
  local st = v.spec and v.spec.pr
  if st and v.mode ~= "status" then
    if v.adapter ~= st.git then
      v.home_adapter = v.home_adapter or v.adapter
      v.adapter = st.git
    end
  elseif v.home_adapter then
    v.adapter, v.home_adapter = v.home_adapter, nil
  end
end

--- Your own adapter (jj in a jj repo), even while a PR is showing.
function M.home(v)
  return v.home_adapter or v.adapter
end

--- Before leaving the PR for status: back to your own adapter.
function M.leave(v)
  if v.home_adapter then
    v.adapter, v.home_adapter = v.home_adapter, nil
  end
end

-- Opening ----------------------------------------------------------------------------

local function git_for(root)
  if not vim.uv.fs_stat(root .. "/.git") then
    return nil, "PR review reads the repo with git: this jj repo needs to be colocated (jj git init --colocate)"
  end
  if vim.fn.executable("git") ~= 1 then
    return nil, "PR review needs `git` on your PATH"
  end
  return require("rift.vcs.git").new(root)
end

local NO_PROMPT = { GIT_TERMINAL_PROMPT = "0" }

--- Make sure the PR's head and base commits are here, fetching them from the
--- repo's own remote into refs/rift/pr/<n>/ when they aren't.
local function ensure_commits(git, repo, p)
  local function has(id)
    return id and git:run({ "cat-file", "-e", id .. "^{commit}" }).code == 0
  end
  if has(p.head) and has(p.base) then
    return p.base
  end
  local res = git:run({
    "fetch",
    "--no-tags",
    "--quiet",
    repo.remote,
    ("+refs/pull/%d/head:refs/rift/pr/%d/head"):format(p.number, p.number),
    ("+refs/heads/%s:refs/rift/pr/%d/base"):format(p.base_ref, p.number),
  }, { env = NO_PROMPT })
  if res.code ~= 0 then
    return nil, ("couldn't fetch PR #%d from %s: %s"):format(p.number, repo.remote, util.first_line(res.stderr):gsub("^fatal: ", ""))
  end
  if not has(p.head) then
    return nil, ("PR #%d's head %s isn't on %s"):format(p.number, p.head:sub(1, 8), repo.remote)
  end
  -- The base branch may have moved since GitHub answered: its fetched tip works as well.
  return has(p.base) and p.base or ("refs/rift/pr/%d/base"):format(p.number)
end

local function apply(st, p)
  for _, k in ipairs({ "number", "title", "url", "draft", "state", "body", "author", "viewer", "base_ref", "head_ref", "head", "decision", "threads" }) do
    st[k] = p[k]
  end
end

local function spec_for(st)
  return {
    kind = "range",
    left = st.base,
    right = st.head,
    merge_base = true,
    left_name = st.base_ref,
    right_name = "#" .. st.number,
    pr = st,
  }
end

--- Show the PR in this tab's rift view, or a new one.
local function show(st, home)
  local View = require("rift.view")
  local v = View.get()
  if not (v and M.home(v).root == home.root) then
    v = View.new(home)
    v:create_layout()
  end
  v:load(spec_for(st))
  return v
end

local function context(opts)
  local home = opts and opts.adapter or require("rift")._detect(opts)
  if not home then
    return
  end
  local git, err = git_for(home.root)
  if not git then
    return util.warn(err)
  end
  return home, git
end

--- Open PR `number` (a number or "#12"), or pick one from the open PRs.
---@param number? integer|string
---@param opts? { adapter?: table }
function M.open(number, opts)
  local home, git = context(opts)
  if not home then
    return
  end
  number = number and tonumber((tostring(number):gsub("^#", "")))
  util.spawn(function()
    local repo, err = gh.repo(git)
    if not repo then
      return util.warn(err)
    end
    if not number then
      return M.pick(home, git, repo)
    end
    local p, perr = gh.pr(git.root, repo, number)
    if not p then
      return util.warn(perr)
    end
    local base, cerr = ensure_commits(git, repo, p)
    if not base then
      return util.warn(cerr)
    end
    local st = { git = git, repo = repo }
    apply(st, p)
    st.base = base
    show(st, home)
  end)
end

--- The open PRs, newest first, in the picker.
function M.pick(home, git, repo)
  local list, err = gh.list(git.root, repo)
  if not list then
    return util.warn(err)
  end
  if #list == 0 then
    return util.notify("no open PRs in " .. repo.slug)
  end
  local items = {}
  for _, p in ipairs(list) do
    local chunks = { { ("#%-5d"):format(p.number), "RiftHash" }, { " " }, { p.title, "RiftFile" } }
    if p.draft then
      chunks[#chunks + 1] = { "  draft", "RiftTag" }
    end
    vim.list_extend(chunks, { { "  " .. p.author, "RiftDim" }, { "  " .. p.head_ref .. " → " .. p.base_ref, "RiftDim" } })
    local preview = { "# " .. p.title, "", ("#%d by %s · `%s` → `%s`"):format(p.number, p.author, p.head_ref, p.base_ref), "" }
    vim.list_extend(preview, vim.split(p.body:gsub("\r", ""), "\n", { plain = true }))
    items[#items + 1] = { chunks = chunks, preview_lines = preview, preview_title = "#" .. p.number, number = p.number }
  end
  require("rift.picker").select(items, { title = "Pull requests · " .. repo.slug }, function(item)
    M.open(item.number, { adapter = home })
  end)
end

-- Threads on the diff -----------------------------------------------------------------

local function utc_offset()
  local now = os.time()
  return os.difftime(now, os.time(os.date("!*t", now)))
end

--- "2026-11-30T10:00:00Z" -> "3h".
function M.ago(iso, now)
  local y, mo, d, h, mi, s = (iso or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if not y then
    return ""
  end
  local t = os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = s }) + utc_offset()
  local secs = math.max(0, (now or os.time()) - t)
  if secs < 60 then
    return "now"
  end
  for _, u in ipairs({ { 31536000, "y" }, { 2592000, "mo" }, { 604800, "w" }, { 86400, "d" }, { 3600, "h" }, { 60, "m" } }) do
    if secs >= u[1] then
      return math.floor(secs / u[1]) .. u[2]
    end
  end
end

local function wrap(text, width)
  local out = {}
  for _, para in ipairs(vim.split((text or ""):gsub("\r", ""), "\n", { plain = true })) do
    if para == "" then
      out[#out + 1] = ""
    else
      local line = ""
      for word in para:gmatch("%S+") do
        if line == "" then
          line = word
        elseif vim.fn.strdisplaywidth(line .. " " .. word) <= width then
          line = line .. " " .. word
        else
          out[#out + 1] = line
          line = word
        end
      end
      out[#out + 1] = line
    end
  end
  while #out > 0 and out[#out] == "" do
    out[#out] = nil
  end
  return out
end

local MAX_LINES = 12 -- per comment shown inline

local function body_lines(lines, bar, bar_hl, text, width, hl)
  local wrapped = wrap(text, width)
  for i, l in ipairs(wrapped) do
    if i > MAX_LINES then
      lines[#lines + 1] = { { bar, bar_hl }, { "…", "RiftDim" } }
      break
    end
    lines[#lines + 1] = { { bar, bar_hl }, { l, hl or "RiftPRBody" } }
  end
end

local function range_label(t)
  if t.start_line and t.start_line ~= t.line then
    return " · lines " .. t.start_line .. "–" .. t.line
  end
  return ""
end

local function thread_virt(t, width)
  local lines = {}
  if t.resolved then
    local c = t.comments[1] or { author = "", body = "" }
    local first = (vim.split(c.body, "\n", { plain = true })[1] or "")
    local text = ("✓ resolved · %s: %s"):format(c.author, first)
    if vim.fn.strdisplaywidth(text) > width then
      text = vim.fn.strcharpart(text, 0, width - 1) .. "…"
    end
    lines[1] = { { "  " }, { text, "RiftPRResolved" } }
    return lines
  end
  local bar = "  ┃ "
  for i, c in ipairs(t.comments) do
    if i > 1 then
      lines[#lines + 1] = { { bar, "RiftPRThread" } }
    end
    lines[#lines + 1] = {
      { bar, "RiftPRThread" },
      { c.author, "RiftPRAuthor" },
      { " · " .. M.ago(c.created) .. (i == 1 and range_label(t) or ""), "RiftDim" },
    }
    body_lines(lines, bar, "RiftPRThread", c.body, width)
  end
  return lines
end

--- Whether a thread belongs on this file's `side` buffer.
local function shows(v, item, path, side)
  return item.path == path and item.side == side and item.line and (side == "RIGHT" or v.resolved.merge_base)
end

--- Open threads, in the panel's file order.
local function anchors(v, st)
  local pos = {}
  for i, idx in ipairs(v.order or {}) do
    pos[v.files[idx].path] = { i = i, idx = idx }
  end
  local out = {}
  local function add(item)
    local p = pos[item.path]
    if p and item.line and (item.side == "RIGHT" or v.resolved.merge_base) then
      out[#out + 1] = { pos = p.i, idx = p.idx, path = item.path, side = item.side, line = item.line }
    end
  end
  for _, t in ipairs(st.threads or {}) do
    if not t.resolved and not t.outdated then
      add(t)
    end
  end
  table.sort(out, function(a, b)
    if a.pos ~= b.pos then
      return a.pos < b.pos
    end
    if a.line ~= b.line then
      return a.line < b.line
    end
    return a.side < b.side
  end)
  return out
end

--- Open (unresolved, current) threads on `path`.
function M.count(st, path)
  local n = 0
  for _, t in ipairs(st.threads or {}) do
    if t.path == path and not t.resolved and not t.outdated and t.line then
      n = n + 1
    end
  end
  return n
end

local map_keys

--- Draw threads on the two diff buffers of file `f`.
--- Called by the view each time it opens a file of a PR.
function M.decorate(v, f, lbuf, rbuf)
  local st = M.state(v)
  if not st or not f then
    return
  end
  for _, b in ipairs({ lbuf, rbuf }) do
    if api.nvim_buf_is_valid(b) then
      api.nvim_buf_clear_namespace(b, ns, 0, -1)
      map_keys(v, b)
    end
  end
  if not reviewing(v) then
    return
  end
  local width = math.max(30, math.min(100, api.nvim_win_get_width(v.wins.right) - 10))
  local function place(buf, item, virt, sign, sign_hl)
    local count = api.nvim_buf_line_count(buf)
    local row = math.min(item.line, count) - 1
    if row < 0 then
      return
    end
    api.nvim_buf_set_extmark(buf, ns, row, 0, { sign_text = sign, sign_hl_group = sign_hl, virt_lines = virt, priority = 20 })
    if item.start_line and item.start_line < item.line then
      for l = math.max(1, item.start_line), math.min(item.line - 1, count) do
        api.nvim_buf_set_extmark(buf, ns, l - 1, 0, { sign_text = "│", sign_hl_group = sign_hl, priority = 20 })
      end
    end
  end
  for side, buf in pairs({ LEFT = lbuf, RIGHT = rbuf }) do
    for _, t in ipairs(st.threads or {}) do
      if not t.outdated and shows(v, t, f.path, side) then
        place(buf, t, thread_virt(t, width), t.resolved and "✓" or "●", t.resolved and "RiftPRResolved" or "RiftPRThread")
      end
    end
  end
  local jump = v.pr_jump
  if jump and jump.path == f.path then
    v.pr_jump = nil
    local win = jump.side == "LEFT" and v.wins.left or v.wins.right
    api.nvim_set_current_win(win)
    pcall(api.nvim_win_set_cursor, win, { jump.line, 0 })
    pcall(vim.cmd, "normal! zz")
  end
end

--- Redraw the current file's threads after they changed.
function M.redecorate(v)
  local f = v.files[v.current or 0]
  if f and v:valid() then
    M.decorate(v, f, api.nvim_win_get_buf(v.wins.left), api.nvim_win_get_buf(v.wins.right))
  end
  v:render()
end

--- Fetch the PR again (threads, title, new commits).
local function reload(v, st)
  local p, err = gh.pr(st.git.root, st.repo, st.number)
  if not p then
    util.warn(err)
    return false
  end
  if p.head ~= st.head then
    local base, cerr = ensure_commits(st.git, st.repo, p)
    if not base then
      util.warn(cerr)
      return false
    end
    apply(st, p)
    st.base = base
    local spec = v.spec
    spec.left, spec.right = st.base, st.head
    v:load(spec, { keep = true })
    return true, true
  else
    apply(st, p)
  end
  if M.state(v) == st then
    M.redecorate(v)
  end
  return true
end

--- R in a PR: fetch the PR again, then refresh the diff.
function M.refresh(v)
  local st = M.state(v)
  util.spawn(function()
    local ok, reloaded = reload(v, st)
    if ok and not reloaded and M.state(v) == st then
      v:refresh()
    end
  end)
end

-- Actions ------------------------------------------------------------------------------------

--- Go to the next (dir 1) or previous (-1) open thread, across files in
--- panel order.
function M.jump(v, dir)
  local st, why = reviewing(v)
  if not st then
    return util.warn(why)
  end
  local list = anchors(v, st)
  if #list == 0 then
    return util.notify("no open threads")
  end
  local cur_pos = 0
  for i, idx in ipairs(v.order) do
    if idx == v.current then
      cur_pos = i
    end
  end
  local win = api.nvim_get_current_win()
  local in_diff = win == v.wins.left or win == v.wins.right
  local line = in_diff and api.nvim_win_get_cursor(win)[1] or (dir > 0 and 0 or math.huge)
  local target
  if dir > 0 then
    for _, e in ipairs(list) do
      if e.pos > cur_pos or (e.pos == cur_pos and e.line > line) then
        target = e
        break
      end
    end
    target = target or list[1]
  else
    for i = #list, 1, -1 do
      local e = list[i]
      if e.pos < cur_pos or (e.pos == cur_pos and e.line < line) then
        target = e
        break
      end
    end
    target = target or list[#list]
  end
  v.pr_jump = target
  if target.idx == v.current then
    M.decorate(v, v.files[v.current], api.nvim_win_get_buf(v.wins.left), api.nvim_win_get_buf(v.wins.right))
  else
    v:expand_to(target.idx)
    v:open_file(target.idx)
    v:focus_line_of(target.idx)
  end
end

local function browse(v)
  local st = M.state(v)
  if not (st and st.url) then
    return
  end
  if vim.ui.open then
    vim.ui.open(st.url)
  else
    util.notify(st.url)
  end
end

M.actions = {
  next_thread = { "next open thread", function(v) M.jump(v, 1) end },
  prev_thread = { "previous open thread", function(v) M.jump(v, -1) end },
  browse = { "open the PR on GitHub", browse },
}

--- Run a PR action by name in the current view.
function M.run(name, sel)
  local v = require("rift.view").get()
  local a = M.actions[name]
  if not a then
    return util.warn("unknown PR action " .. tostring(name))
  end
  if not M.state(v) then
    return util.warn("not in a PR: :RiftPR opens one")
  end
  a[2](v, sel)
end

--- Map the PR keys on a diff buffer of the PR (rift's own read-only buffers).
function map_keys(v, buf)
  local mapped = v.pr_mapped or {}
  v.pr_mapped = mapped
  if mapped[buf] then
    return
  end
  mapped[buf] = true
  for mode_lhs, action in pairs(config.options.keymaps.pr_diff or {}) do
    local mode, lhs = mode_lhs:match("^(%a)%s+(.+)$")
    if mode and action then
      v:map_buf(buf, mode, lhs, function()
        if require("rift.view").get() == v and M.state(v) then
          local sel
          if mode == "x" then
            local l1, l2 = vim.fn.line("v"), vim.fn.line(".")
            api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
            sel = { l1 = math.min(l1, l2), l2 = math.max(l1, l2), win = api.nvim_get_current_win() }
          end
          M.actions[action][2](v, sel)
        else
          api.nvim_feedkeys(vim.keycode(lhs), "n", false)
        end
      end, false, "rift: " .. action)
    end
  end
end

-- Panel and help -----------------------------------------------------------------------------

--- The panel's header for a PR.
function M.header(b, v)
  local st = v.spec.pr
  local first = { { " " }, { "rift", "RiftBrandBold" }, { " · PR ", "RiftDim" }, { "#" .. st.number, "RiftHash" } }
  if st.draft then
    first[#first + 1] = { "  draft", "RiftTag" }
  end
  b:add(first)
  b:add({ { " " }, { st.title, "RiftStrong" } })
  b:add({ { " " }, { st.author .. " · ", "RiftDim" }, { st.head_ref or "", "RiftRev" }, { " → ", "RiftArrow" }, { st.base_ref or "", "RiftRev" } })
  local open, resolved, outdated = 0, 0, 0
  for _, t in ipairs(st.threads or {}) do
    if t.resolved then
      resolved = resolved + 1
    elseif t.outdated or not t.line then
      outdated = outdated + 1
    else
      open = open + 1
    end
  end
  local line = { { " " } }
  local function part(text, hl)
    if #line > 1 then
      line[#line + 1] = { "  " }
    end
    line[#line + 1] = { text, hl }
  end
  part("● " .. open .. " open", open > 0 and "RiftPRThread" or "RiftDim")
  if resolved > 0 then
    part("✓ " .. resolved .. " resolved", "RiftDim")
  end
  if outdated > 0 then
    part(outdated .. " outdated", "RiftDim")
  end
  b:add(line)
  if st.decision == "APPROVED" then
    b:add({ { " " }, { "✓ approved", "RiftAdded" } })
  elseif st.decision == "CHANGES_REQUESTED" then
    b:add({ { " " }, { "changes requested", "RiftRemoved" } })
  end
end

--- Open threads on a file row in the panel.
function M.badge(v, f)
  local st = M.state(v)
  local n = st and M.count(st, f.path) or 0
  if n > 0 then
    return { "●" .. n .. " ", "RiftPRThread" }
  end
end

function M.winbar(v)
  local function k(key, text)
    return "%#RiftKey#" .. key .. "%#RiftDim# " .. text
  end
  local km = config.options.keymaps.pr or {}
  local function key(action, fallback)
    for lhs, a in pairs(km) do
      if a == action then
        return lhs
      end
    end
    return fallback
  end
  return " " .. table.concat({ k("?", "keys"), k(key("next_thread", "]t"), "threads") }, "  ")
end

local function describe(name)
  local a = M.actions[name]
  return a and a[1] or require("rift.actions").describe(name)
end

function M.help_spec()
  return {
    groups = {
      { "Review", { "next_thread", "prev_thread", "browse" } },
      { "Files", { "select", "next_file", "prev_file", "toggle_tree", "goto_file", "copy_path" } },
      { "Revisions", { "next_commit", "prev_commit", "back", "toggle_merge_base", "history" } },
      { "View", { "refresh", "focus_panel", "close", "help" } },
    },
    scopes = { "pr_diff", "pr", "panel" },
    describe = describe,
    extra = { { "]c [c", "next / previous hunk (Vim)" } },
  }
end

function M.help(_)
  require("rift.help").open(nil, M.help_spec())
end

return M
