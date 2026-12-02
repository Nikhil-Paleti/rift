-- PR review: open a GitHub PR in the compare view, see review threads inline,
-- comment, submit a review, reply and resolve. GitHub is reached through the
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

--- Unsent comment, reply and review text, kept when you cancel.
M.drafts = {}

-- Unsent work on a PR (pending code comments, unfinished replies and comments) is kept
-- on disk too, so leaving the PR, editing code or restarting Neovim loses none of it.
M.store_dir = nil -- where drafts are kept (default: Neovim's state dir, rift/review)

local function store_file(slug, number)
  local dir = M.store_dir or (vim.fn.stdpath("state") .. "/rift/review")
  return ("%s/%s-%d.json"):format(dir, (slug:gsub("[/:]", "_")), number)
end

--- Save PR `number`'s drafts (and its pending comments, when given, with the head
--- commit their lines are on) to disk.
function M.save_review(slug, number, pending, head)
  local file = store_file(slug, number)
  local data = {}
  local ok, old = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(file), "\n"))
  end)
  if ok and type(old) == "table" then
    data = old
  end
  if pending then
    data.pending = pending
    data.head = head
  end
  data.drafts = {}
  local prefix = ("%s:%d:"):format(slug, number)
  for k, text in pairs(M.drafts) do
    if k:sub(1, #prefix) == prefix then
      data.drafts[k] = text
    end
  end
  if (not data.pending or #data.pending == 0) and next(data.drafts) == nil then
    pcall(vim.fn.delete, file)
    return
  end
  vim.fn.mkdir(vim.fn.fnamemodify(file, ":h"), "p")
  pcall(vim.fn.writefile, { vim.json.encode(data) }, file)
end

--- Bring back what was saved for PR `st`: its pending comments and drafts.
local function load_review(st)
  local ok, data = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(store_file(st.repo.slug, st.number)), "\n"))
  end)
  if not (ok and type(data) == "table") then
    return
  end
  if type(data.pending) == "table" and #data.pending > 0 and #st.pending == 0 then
    st.pending = data.pending
    -- Their lines are on the commit they were written on. If the PR has moved on,
    -- stay on that commit (as R does) so they're shown and sent where they belong.
    if type(data.head) == "string" and data.head ~= st.head then
      if st.git:run({ "cat-file", "-e", data.head .. "^{commit}" }).code == 0 then
        st.head = data.head
        util.warn(("PR #%d has new commits since you wrote your %d pending comments: this shows the commit you wrote them on. Submit or drop them, then R to see the new commits"):format(st.number, #st.pending))
      else
        util.warn(("PR #%d has new commits since you wrote your %d pending comments, and that commit is gone: check their lines before you submit"):format(st.number, #st.pending))
      end
    end
  end
  for k, text in pairs(type(data.drafts) == "table" and data.drafts or {}) do
    M.drafts[k] = M.drafts[k] or text
  end
end

--- The key's PR ("owner/name:12:..."), for saving a draft.
local function save_for_key(key)
  local slug, number = key:match("^(.-):(%d+):")
  if slug then
    M.save_review(slug, tonumber(number))
  end
end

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

M.git_for = git_for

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
  for _, k in ipairs({ "number", "title", "url", "draft", "state", "body", "author", "viewer", "base_ref", "head_ref", "head", "decision", "threads", "created", "comments", "reviews" }) do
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

--- Open PR `number` (a number or "#12"), or list PRs on the view named by `number`
--- (see M.views: mine, closed, review, all), or on your open ones when it's nil.
---@param number? integer|string
---@param opts? { adapter?: table }
function M.open(number, opts)
  local index, perr
  number, index, perr = require("rift.ghlist").parse(M.views, number)
  if perr then
    return util.warn(perr)
  end
  local home, git = context(opts)
  if not home then
    return
  end
  util.spawn(function()
    local repo, err = gh.repo(git)
    if not repo then
      return util.warn(err)
    end
    if not number then
      return M.pick(home, git, repo, index)
    end
    local p, perr = gh.pr(git.root, repo, number)
    if not p then
      return util.warn(perr)
    end
    local base, cerr = ensure_commits(git, repo, p)
    if not base then
      return util.warn(cerr)
    end
    local st = { git = git, repo = repo, pending = {} }
    apply(st, p)
    st.base = base
    load_review(st)
    show(st, home)
  end)
end

--- The PR list's views, one GitHub search each. :RiftPR opens on the first; :RiftPR <arg>
--- on the one with that arg.
M.views = {
  { name = "Mine open", arg = "mine", q = "is:open author:@me", empty = "You have no open PRs here", mine = true },
  { name = "Mine closed", arg = "closed", q = "is:closed author:@me", empty = "You have no closed PRs here", mine = true },
  -- Asked of you by name: team requests (code owners) would bury these.
  { name = "Review requests", arg = "review", q = "is:open user-review-requested:@me", empty = "Nobody is waiting on your review" },
  { name = "All open", arg = "all", q = "is:open", empty = "No open PRs" },
}

local REVIEW_MARK = {
  approved = { "✓ approved", "RiftAdded" },
  changes = { "✗ changes", "RiftRemoved" },
}

local function pr_item(p, show_author)
  local chunks = { { ("#%-6d"):format(p.number), "RiftHash" }, { " " }, { p.title, "RiftFile" } }
  local function add(text, hl)
    chunks[#chunks + 1] = { "  " .. text, hl }
  end
  if p.state == "merged" or p.state == "closed" then
    add(p.state, p.state == "merged" and "RiftTagRemote" or "RiftDim")
  elseif p.draft then
    add("draft", "RiftTag")
  end
  if p.state == "open" and REVIEW_MARK[p.review] then
    add(REVIEW_MARK[p.review][1], REVIEW_MARK[p.review][2])
  end
  local ago = M.ago(p.updated_at)
  if ago ~= "" then
    add(ago, "RiftDim")
  end
  if show_author then
    add(p.author, "RiftPRAuthor")
  end
  add(p.head_ref .. " → " .. p.base_ref, "RiftDim")
  local preview = { "# " .. p.title, "", ("#%d by %s · `%s` → `%s` · %s"):format(p.number, p.author, p.head_ref, p.base_ref, p.state), "" }
  vim.list_extend(preview, vim.split(p.body:gsub("\r", ""), "\n", { plain = true }))
  return { chunks = chunks, preview_lines = preview, preview_title = "#" .. p.number, number = p.number }
end

--- The PR list as a rift.ghlist source.
local function source(home, git, repo)
  return {
    noun = "PRs",
    title = "Pull requests",
    views = M.views,
    search = function(q)
      return gh.search(git.root, repo, q)
    end,
    item = pr_item,
    open = function(number)
      M.open(number, { adapter = home })
    end,
  }
end

--- The PR list, on view `index` (default: your open PRs), or the results of
--- GitHub search `query` across all PRs when it's given (see rift.ghlist).
function M.pick(home, git, repo, index, query)
  require("rift.ghlist").pick(source(home, git, repo), repo.slug, index, query)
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

M.wrap = wrap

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

local function thread_virt(t, width, draft)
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
  local km = config.options.keymaps.pr_diff or {}
  local function key(action)
    for lhs, a in pairs(km) do
      if a == action then
        return (lhs:gsub("^%a%s+", ""))
      end
    end
  end
  local foot = { { bar, "RiftPRThread" } }
  for _, k in ipairs({ { "reply", "reply" }, { "resolve", "resolve" } }) do
    local lhs = key(k[1])
    if lhs then
      vim.list_extend(foot, { { lhs, "RiftKey" }, { " " .. k[2] .. "  ", "RiftDim" } })
    end
  end
  lines[#lines + 1] = foot
  -- Your unfinished reply, kept until you post it (r) or clear it.
  if draft and draft ~= "" then
    lines[#lines + 1] = { { "  ┃ ", "RiftPRPending" }, { "draft reply", "RiftPRPending" }, { " · not posted · r finishes it", "RiftDim" } }
    body_lines(lines, "  ┃ ", "RiftPRPending", draft, width, "RiftDim")
  end
  return lines
end

local function pending_virt(c, width)
  local lines = { { { "  ┃ ", "RiftPRPending" }, { "pending", "RiftPRPending" }, { range_label(c) .. " · sent when you submit the review", "RiftDim" } } }
  body_lines(lines, "  ┃ ", "RiftPRPending", c.body, width)
  return lines
end

--- Whether a thread or pending comment belongs on this file's `side` buffer.
local function shows(v, item, path, side)
  return item.path == path and item.side == side and item.line and (side == "RIGHT" or v.resolved.merge_base)
end

--- Open threads and pending comments, in the panel's file order.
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
  for _, c in ipairs(st.pending) do
    add(c)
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

--- Open (unresolved, current) threads plus pending comments on `path`.
function M.count(st, path)
  local n = 0
  for _, t in ipairs(st.threads or {}) do
    if t.path == path and not t.resolved and not t.outdated and t.line then
      n = n + 1
    end
  end
  for _, c in ipairs(st.pending) do
    if c.path == path then
      n = n + 1
    end
  end
  return n
end

--- Where each line of the buffer in `win` sits in the aligned diff, once the
--- diff's filler lines are counted: pos[l] is line l's row, 1-based.
local function diff_rows(win, count)
  local pos, n = {}, 0
  api.nvim_win_call(win, function()
    for l = 1, count do
      n = n + vim.fn.diff_filler(l) + 1
      pos[l] = n
    end
  end)
  return pos
end

--- The last line whose aligned row is at or before `row`; 0 when none is.
local function line_at(pos, row)
  local lo, hi = 0, #pos
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if pos[mid] <= row then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return lo
end

--- A row that looks like the diff's own filler in `win`: its fill character
--- across the window, in DiffDelete.
local function filler_line(win)
  local fc = api.nvim_get_option_value("fillchars", { win = win })
  local ch = fc:match("diff:([^,]+)") or "-"
  return { { ch:rep(api.nvim_win_get_width(win)), "DiffDelete" } }
end

--- Draw the comment blocks of both sides, and a band of the same height on
--- the other side at the same spot, so a comment doesn't push the lines below
--- it out of line with the other side. Within one spot the left side's blocks
--- come first, then the right side's, each facing blank lines. A comment on
--- lines only one side has (an added block) faces the other side's filler, so
--- its band there is drawn as more filler: the whole block then lines up.
--- `blocks[side]` is a list of { row = 0-based row it hangs under, virt = lines }.
local function align(v, bufs, blocks)
  local wins = { LEFT = v.wins.left, RIGHT = v.wins.right }
  local paired = true
  for side, buf in pairs(bufs) do
    local w = wins[side]
    paired = paired and w and api.nvim_win_is_valid(w) and api.nvim_win_get_buf(w) == buf and vim.wo[w].diff
  end
  local pos = {}
  if paired and (#blocks.LEFT > 0 or #blocks.RIGHT > 0) then
    for side, buf in pairs(bufs) do
      pos[side] = diff_rows(wins[side], api.nvim_buf_line_count(buf))
    end
  else
    paired = false
  end
  -- Spots on each side, by the row they hang under: the left side's lines
  -- (its own or blank), then the right side's.
  -- Bands that fall inside the other side's filler come last, next to it.
  local spots = { LEFT = {}, RIGHT = {} }
  local function spot(side, row)
    local key = row < 0 and "above" or row
    spots[side][key] = spots[side][key] or { row = math.max(row, 0), above = row < 0, LEFT = {}, RIGHT = {}, fill = {} }
    return spots[side][key]
  end
  for _, side in ipairs({ "LEFT", "RIGHT" }) do
    local other = side == "LEFT" and "RIGHT" or "LEFT"
    for _, b in ipairs(blocks[side]) do
      vim.list_extend(spot(side, b.row)[side], b.virt)
      if paired then
        local at = pos[side][b.row + 1]
        local l = line_at(pos[other], at)
        local s = spot(other, l - 1)
        -- Not right under a line of the other side: inside its filler.
        local in_filler = (pos[other][l] or 0) < at
        local list = in_filler and s.fill or s[side]
        local row = in_filler and filler_line(wins[other]) or {}
        for _ = 1, #b.virt do
          list[#list + 1] = row
        end
      end
    end
  end
  for side, buf in pairs(bufs) do
    for _, s in pairs(spots[side]) do
      local virt = vim.list_extend(vim.list_extend(vim.list_extend({}, s.LEFT), s.RIGHT), s.fill)
      api.nvim_buf_set_extmark(buf, ns, s.row, 0, { virt_lines = virt, virt_lines_above = s.above, priority = 20 })
    end
  end
end

local map_keys

--- Draw threads and pending comments on the two diff buffers of file `f`.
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
  local bufs = { LEFT = lbuf, RIGHT = rbuf }
  -- Each side's blocks, by the row they hang under: { row = 0-based, virt = lines }.
  local blocks = { LEFT = {}, RIGHT = {} }
  local function place(side, item, virt, sign, sign_hl)
    local buf = bufs[side]
    local count = api.nvim_buf_line_count(buf)
    local row = math.min(item.line, count) - 1
    if row < 0 then
      return
    end
    api.nvim_buf_set_extmark(buf, ns, row, 0, { sign_text = sign, sign_hl_group = sign_hl, priority = 20 })
    if item.start_line and item.start_line < item.line then
      for l = math.max(1, item.start_line), math.min(item.line - 1, count) do
        api.nvim_buf_set_extmark(buf, ns, l - 1, 0, { sign_text = "│", sign_hl_group = sign_hl, priority = 20 })
      end
    end
    blocks[side][#blocks[side] + 1] = { row = row, virt = virt }
  end
  for side in pairs(bufs) do
    for _, t in ipairs(st.threads or {}) do
      if not t.outdated and shows(v, t, f.path, side) then
        place(side, t, thread_virt(t, width, M.drafts[("%s:%d:reply:%s"):format(st.repo.slug, st.number, t.id)]), t.resolved and "✓" or "●", t.resolved and "RiftPRResolved" or "RiftPRThread")
      end
    end
    for _, c in ipairs(st.pending) do
      if shows(v, c, f.path, side) then
        place(side, c, pending_virt(c, width), "+", "RiftPRPending")
      end
    end
  end
  align(v, bufs, blocks)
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

--- Fetch the PR again (threads, title, new commits). When a newer fetch
--- starts before this one answers, this one's answer is dropped: it may
--- predate a reply or resolve shown in the meantime.
local function reload(v, st)
  st.reloads = (st.reloads or 0) + 1
  local seq = st.reloads
  local p, err = gh.pr(st.git.root, st.repo, st.number)
  if st.reloads ~= seq then
    return true
  end
  if not p then
    util.warn(err)
    return false
  end
  if p.head ~= st.head then
    if #st.pending > 0 then
      local head = st.head
      apply(st, p)
      st.head = head
      util.warn(("PR #%d has new commits: submit or drop your %d pending comments, then R to see them"):format(st.number, #st.pending))
    else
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
    end
  else
    apply(st, p)
  end
  if M.state(v) == st then
    M.redecorate(v)
  end
  if M.refresh_conversation then
    M.refresh_conversation(st)
  end
  return true
end

--- Fetch the PR again without waiting for it: a reply or resolve already
--- shows, and this catches up with the rest of what GitHub has.
local function reload_later(v, st)
  util.spawn(reload, v, st)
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

-- The text editor (comments, replies, the review) ------------------------------------------

local function close_composer(c)
  if c.win and api.nvim_win_is_valid(c.win) then
    pcall(api.nvim_win_close, c.win, true)
  end
  if c.buf and api.nvim_buf_is_valid(c.buf) then
    pcall(api.nvim_buf_delete, c.buf, { force = true })
  end
  if M.composer == c then
    M.composer = nil
  end
  if c.back and api.nvim_win_is_valid(c.back) then
    api.nvim_set_current_win(c.back)
  end
  if c.on_close then
    c.on_close()
  end
end

local function text_of(buf)
  return (table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):gsub("^%s*\n", ""):gsub("%s+$", ""))
end

--- A markdown split at the bottom of the rift tab. <C-s> (or :w) sends, q
--- cancels and keeps the draft.
---@param v? table the rift view to open it under (nil: under the current window)
---@param opts { title: string, verb: string, key: string, initial?: string, allow_empty?: boolean, scheme?: string,
---  submit: fun(text: string): boolean, on_close?: fun() } submit runs in a coroutine; true closes the editor.
local function compose(v, opts)
  if M.composer then
    close_composer(M.composer)
  end
  local c = { back = api.nvim_get_current_win(), on_close = opts.on_close }
  local buf = api.nvim_create_buf(false, true)
  c.buf = buf
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  pcall(api.nvim_buf_set_name, buf, "rift://" .. (opts.scheme or "pr") .. "/" .. opts.key)
  local initial = M.drafts[opts.key] or opts.initial or ""
  api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(initial, "\n", { plain = true }))
  vim.bo[buf].modified = false
  pcall(function()
    vim.bo[buf].filetype = "markdown"
  end)
  if v and v:valid() then
    api.nvim_set_current_win(v.wins.right)
  end
  vim.cmd("botright 10split")
  c.win = api.nvim_get_current_win()
  api.nvim_win_set_buf(c.win, buf)
  vim.wo[c.win].winfixheight = true
  -- Keep rift's hint bar at the very bottom, under the composer.
  if v and v:valid() then
    v:hints_to_bottom()
  end
  vim.wo[c.win].wrap = true
  local function k(key, text)
    return "%#RiftKey#" .. key .. "%#RiftDim# " .. text
  end
  vim.wo[c.win].winbar = "%#RiftWinbarRev# " .. util.sl_escape(opts.title) .. " %#RiftWinbarSep#│ " .. k("<C-s>", opts.verb) .. "  " .. k("q", "cancel")
  M.composer = c

  local function submit()
    if c.busy then
      return
    end
    local text = text_of(buf)
    if text == "" and not opts.allow_empty then
      return util.warn("nothing written yet")
    end
    c.busy = true
    util.spawn(function()
      local ok = opts.submit(text)
      c.busy = false
      if ok then
        M.drafts[opts.key] = nil
        c.sent = true
        save_for_key(opts.key)
        close_composer(c)
      end
    end)
  end
  c.submit = submit
  local map = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set({ "n", "i" }, "<C-s>", function()
    vim.cmd("stopinsert")
    submit()
  end, map)
  -- However it closes without being sent (q, :q, closing the tab), keep what's written.
  local function keep()
    if c.sent or c.kept then
      return
    end
    c.kept = true
    local text = text_of(buf)
    if text ~= "" and text ~= (opts.initial or "") then
      M.drafts[opts.key] = text
      save_for_key(opts.key)
      util.notify("draft kept: it's saved and comes back next time")
    elseif M.drafts[opts.key] then
      -- Emptied (or back to where it started): the draft goes, on disk too.
      M.drafts[opts.key] = nil
      save_for_key(opts.key)
      util.notify("draft deleted")
    else
      return
    end
    if v and v:valid() then
      pcall(M.redecorate, v)
    end
  end
  vim.keymap.set("n", "q", function()
    keep()
    close_composer(c)
  end, map)
  api.nvim_create_autocmd("BufWipeout", { buffer = buf, once = true, callback = keep })
  api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = submit })
  api.nvim_win_set_cursor(c.win, { 1, 0 })
  if initial == "" then
    vim.cmd("startinsert")
  end
  return c
end

M.compose = compose

-- Actions ------------------------------------------------------------------------------------

local function side_of(v, win)
  return win == v.wins.left and "LEFT" or "RIGHT"
end

--- Lines GitHub takes comments on: the changed lines and the 3 around them.
local function commentable(v, side, l1, l2)
  local L = api.nvim_buf_get_lines(api.nvim_win_get_buf(v.wins.left), 0, -1, false)
  local R = api.nvim_buf_get_lines(api.nvim_win_get_buf(v.wins.right), 0, -1, false)
  for _, h in ipairs(require("rift.hunks").diff(L, R)) do
    local s, n = h[1], h[2]
    if side == "RIGHT" then
      s, n = h[3], h[4]
    end
    local lo, hi = s - 3, s + math.max(n, 1) - 1 + 3
    if l1 >= lo and l2 <= hi then
      return true
    end
  end
  return false
end

local function thread_at(v, st, side, line)
  local f = v.files[v.current or 0]
  if not f then
    return
  end
  local best
  for _, t in ipairs(st.threads or {}) do
    if not t.outdated and shows(v, t, f.path, side) then
      if t.line == line then
        return t
      end
      if t.start_line and t.start_line <= line and line < t.line then
        best = best or t
      end
    end
  end
  return best
end

local function cursor_sel(v)
  local win = api.nvim_get_current_win()
  if win ~= v.wins.left and win ~= v.wins.right then
    return nil
  end
  local l = api.nvim_win_get_cursor(win)[1]
  return { l1 = l, l2 = l, win = win }
end

local function comment(v, sel)
  local st, why = reviewing(v)
  if not st then
    return util.warn(why)
  end
  sel = sel or cursor_sel(v)
  if not sel then
    return util.notify("put the cursor on a line of the diff to comment")
  end
  local f = v.files[v.current or 0]
  local side = side_of(v, sel.win)
  if side == "LEFT" and not v.resolved.merge_base then
    return util.warn("comments on the left side need the merge base: press m to turn it back on")
  end
  if not commentable(v, side, sel.l1, sel.l2) then
    return util.warn("GitHub only takes comments on changed lines and the 3 lines around them")
  end
  local existing
  for i, c in ipairs(st.pending) do
    if c.path == f.path and c.side == side and c.line == sel.l2 then
      existing = i
    end
  end
  local where = f.path .. ":" .. (sel.l1 ~= sel.l2 and (sel.l1 .. "–" .. sel.l2) or sel.l2)
  compose(v, {
    title = (existing and "edit comment · " or "comment · ") .. where,
    verb = existing and "save (empty drops it)" or "add",
    key = ("%s:%d:%s:%s:%d"):format(st.repo.slug, st.number, f.path, side, sel.l2),
    initial = existing and st.pending[existing].body or nil,
    allow_empty = existing ~= nil,
    submit = function(text)
      if existing and text == "" then
        table.remove(st.pending, existing)
      elseif existing then
        st.pending[existing].body = text
      else
        st.pending[#st.pending + 1] = {
          path = f.path,
          side = side,
          line = sel.l2,
          start_line = sel.l1 ~= sel.l2 and sel.l1 or nil,
          body = text,
        }
      end
      M.save_review(st.repo.slug, st.number, st.pending, st.head)
      M.redecorate(v)
      return true
    end,
  })
end

--- `t` as it is in the PR now: a fetch since may have replaced the threads.
local function current(st, t)
  for _, x in ipairs(st.threads or {}) do
    if x.id == t.id then
      return x
    end
  end
  return t
end

local function reply(v)
  local st, why = reviewing(v)
  if not st then
    return util.warn(why)
  end
  local sel = cursor_sel(v)
  local t = sel and thread_at(v, st, side_of(v, sel.win), sel.l1)
  if not t then
    return util.notify("no review thread on this line: ]t goes to the next one")
  end
  local first = t.comments[1]
  compose(v, {
    title = "reply to " .. (first and first.author or "thread"),
    verb = "reply",
    key = st.repo.slug .. ":" .. st.number .. ":reply:" .. t.id,
    submit = function(text)
      local res, err = gh.reply(st.git.root, st.repo, st.number, first.db, text)
      if not res then
        util.warn("GitHub didn't take the reply: " .. err)
        return false
      end
      -- Show the reply from GitHub's answer now; fetching the whole PR again
      -- can take a while on a big one, so that runs after the editor closes.
      local user = type(res.user) == "table" and res.user.login or nil
      local cur = current(st, t)
      cur.comments[#cur.comments + 1] = {
        id = res.node_id,
        db = res.id,
        body = type(res.body) == "string" and res.body or text,
        author = user or st.viewer or "you",
        created = res.created_at or os.date("!%Y-%m-%dT%H:%M:%SZ"),
      }
      if M.state(v) == st then
        M.redecorate(v)
      end
      util.notify("replied")
      reload_later(v, st)
      return true
    end,
  })
end

local function resolve(v)
  local st, why = reviewing(v)
  if not st then
    return util.warn(why)
  end
  local sel = cursor_sel(v)
  local t = sel and thread_at(v, st, side_of(v, sel.win), sel.l1)
  if not t then
    return util.notify("no review thread on this line: ]t goes to the next one")
  end
  local want = not t.resolved
  util.spawn(function()
    local res, err = gh.set_resolved(st.git.root, st.repo, t.id, want)
    if not res then
      return util.warn(("couldn't %s the thread: %s"):format(want and "resolve" or "reopen", err))
    end
    -- Flip it here now, and fetch the PR again in the background.
    current(st, t).resolved = want
    if M.state(v) == st then
      M.redecorate(v)
    end
    util.notify(want and "thread resolved" or "thread reopened")
    reload_later(v, st)
  end)
end

--- Go to the next (dir 1) or previous (-1) open thread or pending comment,
--- across files in panel order.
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

local EVENTS = {
  { event = "COMMENT", label = "Comment", desc = "feedback without approving" },
  { event = "APPROVE", label = "Approve", desc = "approve the changes" },
  { event = "REQUEST_CHANGES", label = "Request changes", desc = "feedback that must be addressed" },
}

local function submit(v)
  local st = M.state(v)
  if not st then
    return util.warn("not in a PR")
  end
  local n = #st.pending
  local own = st.viewer and st.viewer == st.author
  local items = {}
  for _, e in ipairs(EVENTS) do
    if e.event == "COMMENT" or not own then
      items[#items + 1] = { chunks = { { e.label, "RiftStrong" }, { "  " .. e.desc, "RiftDim" } }, event = e }
    end
  end
  local title = ("Submit review on #%d · %d pending comment%s"):format(st.number, n, n == 1 and "" or "s")
  require("rift.picker").select(items, { title = title, preview = false }, function(item)
    local e = item.event
    compose(v, {
      title = e.label .. " #" .. st.number .. (n > 0 and (" with " .. n .. " comment" .. (n == 1 and "" or "s")) or ""),
      verb = "submit" .. (e.event ~= "REQUEST_CHANGES" and " (a message is optional)" or ""),
      key = st.repo.slug .. ":" .. st.number .. ":review",
      allow_empty = true,
      submit = function(text)
        if e.event == "REQUEST_CHANGES" and text == "" then
          util.warn("say what should change: GitHub needs a message to request changes")
          return false
        end
        if e.event == "COMMENT" and text == "" and #st.pending == 0 then
          util.warn("nothing to submit: write a message, or add comments with c first")
          return false
        end
        local res, err = gh.submit(st.git.root, st.repo, st.number, {
          event = e.event,
          body = text,
          commit = st.head,
          comments = st.pending,
        })
        if not res then
          local n = #st.pending
          util.warn("GitHub didn't take the review: " .. err .. (n > 0 and (" (your pending comment" .. (n == 1 and " is" or "s are") .. " kept)") or ""))
          return false
        end
        local sent = #st.pending
        st.pending = {}
        M.save_review(st.repo.slug, st.number, st.pending)
        reload(v, st)
        util.notify(("review submitted: %s%s"):format(e.label:lower(), sent > 0 and (", " .. sent .. " comment" .. (sent == 1 and "" or "s")) or ""))
        return true
      end,
    })
  end)
end

-- The conversation: the description, comments on the PR itself and review summaries --------

local REVIEW_VERB = {
  APPROVED = { "approved", "RiftAdded" },
  CHANGES_REQUESTED = { "requested changes", "RiftRemoved" },
  COMMENTED = { "reviewed", "RiftPRThread" },
  DISMISSED = { "review dismissed", "RiftDim" },
}

--- Everything in the conversation, oldest first after the description.
--- Each entry: { kind = "description" | "comment" | "review", author, created, body, ... }.
function M.timeline(st)
  local items = {}
  for _, c in ipairs(st.comments or {}) do
    items[#items + 1] = { kind = "comment", author = c.author, created = c.created, body = c.body, db = c.db }
  end
  for _, r in ipairs(st.reviews or {}) do
    -- A plain review with no summary is only code comments: they show inline.
    if r.body ~= "" or r.state ~= "COMMENTED" then
      items[#items + 1] = { kind = "review", author = r.author, created = r.created, body = r.body, state = r.state, count = r.count }
    end
  end
  table.sort(items, function(a, b)
    return (a.created or "") < (b.created or "")
  end)
  table.insert(items, 1, { kind = "description", author = st.author, created = st.created, body = st.body })
  return items
end

--- Lines and highlights for the conversation buffer, and the first line of each entry.
local function conversation_lines(st, width)
  local lines, marks, starts = {}, {}, {}
  local function add(chunks)
    local text, col = "", 0
    for _, ch in ipairs(chunks) do
      if ch[2] then
        marks[#marks + 1] = { #lines, col, col + #ch[1], ch[2] }
      end
      text = text .. ch[1]
      col = col + #ch[1]
    end
    lines[#lines + 1] = text
  end
  add({ { "#" .. st.number .. " ", "RiftHash" }, { st.title, "RiftStrong" } })
  add({ { st.author .. " · " .. (st.head_ref or "") .. " → " .. (st.base_ref or ""), "RiftDim" } })
  for _, it in ipairs(M.timeline(st)) do
    add({})
    starts[#starts + 1] = #lines + 1
    local what, hl
    if it.kind == "description" then
      what, hl = "opened the PR", "RiftDim"
    elseif it.kind == "comment" then
      what, hl = "commented", "RiftDim"
    else
      local v = REVIEW_VERB[it.state] or { it.state:lower(), "RiftDim" }
      what, hl = v[1], v[2]
    end
    local head = { { it.author, "RiftPRAuthor" }, { " " }, { what, hl } }
    if it.kind == "review" and it.count > 0 then
      head[#head + 1] = { (" · %d code comment%s"):format(it.count, it.count == 1 and "" or "s"), "RiftDim" }
    end
    local ago = M.ago(it.created)
    if ago ~= "" then
      head[#head + 1] = { " · " .. ago, "RiftDim" }
    end
    add(head)
    local body = wrap(it.body, width - 2)
    if #body == 0 then
      add({ { "  " }, { it.kind == "description" and "No description." or "(no message)", "RiftDim" } })
    end
    for _, l in ipairs(body) do
      add({ { "  " }, { l, "RiftPRBody" } })
    end
  end
  return lines, marks, starts
end

local function conversation_entry(c)
  local row = api.nvim_win_get_cursor(c.win)[1]
  local idx = 1
  for i, s in ipairs(c.starts) do
    if s <= row then
      idx = i
    end
  end
  return M.timeline(c.st)[idx]
end

local function close_conversation()
  local c = M.conversation
  M.conversation = nil
  if c and api.nvim_win_is_valid(c.win) then
    api.nvim_win_close(c.win, true)
  end
end

local function render_conversation(c)
  local width = api.nvim_win_get_width(c.win)
  local lines, marks, starts = conversation_lines(c.st, math.min(width, 100))
  c.starts = starts
  vim.bo[c.buf].modifiable = true
  api.nvim_buf_set_lines(c.buf, 0, -1, false, lines)
  vim.bo[c.buf].modifiable = false
  api.nvim_buf_clear_namespace(c.buf, ns, 0, -1)
  for _, m in ipairs(marks) do
    api.nvim_buf_set_extmark(c.buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
end

local conversation

--- `body` as a Markdown quote with a blank line under it, or nil when it's empty.
function M.quote(body)
  if vim.trim(body or "") == "" then
    return nil
  end
  local q = {}
  for _, l in ipairs(vim.split(vim.trim(body:gsub("\r", "")), "\n", { plain = true })) do
    q[#q + 1] = l == "" and ">" or ("> " .. l)
  end
  return table.concat(q, "\n") .. "\n\n"
end

--- Write a comment on the PR itself; `quote` starts it with a quoted entry.
local function conversation_comment(v, quote)
  local st = M.state(v)
  if not st then
    return util.warn("not in a PR")
  end
  local reopen = M.conversation ~= nil
  local row = reopen and api.nvim_win_get_cursor(M.conversation.win)[1] or nil
  close_conversation()
  local initial = quote and M.quote(quote.body)
  local sent = false
  local c = compose(v, {
    title = quote and ("reply to " .. quote.author .. " on #" .. st.number) or ("comment on #" .. st.number),
    verb = "comment",
    key = st.repo.slug .. ":" .. st.number .. ":conversation" .. (quote and (":" .. (quote.db or quote.kind)) or ""),
    initial = initial,
    submit = function(text)
      if initial and text == vim.trim(initial) then
        util.warn("nothing written yet")
        return false
      end
      local res, err = gh.comment(st.git.root, st.repo, st.number, text)
      if not res then
        util.warn("GitHub didn't take the comment: " .. err)
        return false
      end
      reload(v, st)
      sent = true
      util.notify("commented on #" .. st.number)
      return true
    end,
    on_close = function()
      if reopen and M.state(v) == st then
        vim.schedule(function()
          conversation(v, { last = sent, row = not sent and row or nil })
        end)
      end
    end,
  })
  if c and initial then
    api.nvim_win_set_cursor(c.win, { api.nvim_buf_line_count(c.buf), 0 })
    vim.cmd("startinsert")
  end
end

--- C: the PR's conversation in a window over the diff.
---@param opts? { last?: boolean, row?: integer }
conversation = function(v, opts)
  opts = opts or {}
  local st = M.state(v)
  if not st then
    return util.warn("not in a PR")
  end
  close_conversation()
  local width = math.min(100, vim.o.columns - 4)
  local height = math.max(5, vim.o.lines - 6)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  pcall(api.nvim_buf_set_name, buf, "rift://pr/" .. st.number .. "/conversation")
  local win = api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = 1,
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = " #" .. st.number .. " conversation ",
    title_pos = "center",
    zindex = 50,
  })
  vim.wo[win].winhighlight = "Normal:RiftNormal,FloatBorder:RiftBorder,FloatTitle:RiftTitle"
  vim.wo[win].wrap = true
  vim.wo[win].cursorline = true
  local c = { st = st, win = win, buf = buf, v = v }
  M.conversation = c
  render_conversation(c)
  local km = config.options.keymaps.pr_conversation or {}
  local foot = {}
  for _, a in ipairs({ { "comment", "comment" }, { "reply", "quote reply" }, { "submit", "review" }, { "close", "close" } }) do
    for lhs, action in pairs(km) do
      if action == a[1] then
        foot[#foot + 1] = lhs .. " " .. a[2]
        break
      end
    end
  end
  pcall(api.nvim_win_set_config, win, { footer = " " .. table.concat(foot, "  ") .. " ", footer_pos = "right" })
  local acts = {
    comment = function()
      conversation_comment(v)
    end,
    reply = function()
      conversation_comment(v, conversation_entry(c))
    end,
    next = function()
      local row = api.nvim_win_get_cursor(win)[1]
      for _, s in ipairs(c.starts) do
        if s > row then
          return api.nvim_win_set_cursor(win, { s, 0 })
        end
      end
    end,
    prev = function()
      local row = api.nvim_win_get_cursor(win)[1]
      for i = #c.starts, 1, -1 do
        if c.starts[i] < row then
          return api.nvim_win_set_cursor(win, { c.starts[i], 0 })
        end
      end
    end,
    refresh = function()
      util.spawn(function()
        if reload(v, st) and M.conversation == c and api.nvim_win_is_valid(win) then
          render_conversation(c)
        end
      end)
    end,
    submit = function()
      close_conversation()
      M.actions.submit[2](v)
    end,
    browse = function()
      M.actions.browse[2](v)
    end,
    close = close_conversation,
  }
  for lhs, action in pairs(km) do
    if action and acts[action] then
      vim.keymap.set("n", lhs, acts[action], { buffer = buf, nowait = true, silent = true, desc = "rift: " .. action })
    end
  end
  vim.keymap.set("n", "<Esc>", close_conversation, { buffer = buf, nowait = true, silent = true })
  local target = opts.row or (opts.last and c.starts[#c.starts]) or 1
  pcall(api.nvim_win_set_cursor, win, { math.min(target, api.nvim_buf_line_count(buf)), 0 })
  return c
end

--- Redraw the conversation after the PR was fetched again.
function M.refresh_conversation(st)
  local c = M.conversation
  if c and c.st == st and api.nvim_win_is_valid(c.win) then
    render_conversation(c)
  end
end

-- The PR's stack in the graph -------------------------------------------------------

--- 2: the graph of the PR's whole stack (trunk up to its branch, and what's built on
--- it), any PR. Your own branch is a bookmark already; someone else's is fetched first
--- (just that branch, untracked), and a PR whose branch is gone (merged, or from a fork)
--- is fetched from GitHub's copy of its head.
local function graph(v)
  local a = M.home(v)
  local st = M.state(v)
  if a.kind ~= "jj" then
    return require("rift.screen").go("log", a)
  end
  util.spawn(function()
    local remote = require("rift.remote")
    local q = function(x)
      return '"' .. x:gsub('"', '\\"') .. '"'
    end
    local function has(revset)
      return vim.trim(a:run({ "log", "--no-graph", "-r", revset, "-T", '"x"' }).stdout) ~= ""
    end
    local rem = remote.remotes(a)[1] or "origin"
    local head = ("bookmarks(exact:%s)"):format(q(st.head_ref))
    -- A bookmark of the same name is the PR's branch only if the PR's head is on it
    -- (a fork's PR from its own `main` isn't your main).
    if not has(head) or (st.head and not has(("present(%s) & ::%s"):format(st.head, head))) then
      head = ("remote_bookmarks(exact:%s, exact:%s)"):format(q(st.head_ref), q(rem))
      remote.fetch_branch(a, rem, st.head_ref)
      if not has(head) or (st.head and not has(("%s & present(%s)"):format(head, st.head))) then
        -- Gone or not the PR's branch (a fork): GitHub's copy of the PR head.
        local ref = ("pr/%d"):format(st.number)
        util.system({ "git", "fetch", "--quiet", "--no-tags", rem, ("+refs/pull/%d/head:refs/remotes/%s/%s"):format(st.number, rem, ref) }, { cwd = a.root })
        a:run({ "git", "import" }, true)
        head = ("remote_bookmarks(exact:%s, exact:%s)"):format(q(ref), q(rem))
        if not has(head) then
          return util.warn(("couldn't fetch #%d's commits from %s"):format(st.number, rem))
        end
      end
    end
    local revs = ("(trunk()..%s) | descendants(%s)"):format(head, head)
    vim.schedule(function()
      for _, l in ipairs(require("rift.log").all()) do
        if l.adapter.root == a.root then
          api.nvim_set_current_tabpage(l.tab)
          l.revs, l.all = revs, false
          return l:refresh()
        end
      end
      require("rift.log").open({ adapter = a, revs = revs })
    end)
  end)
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
  comment = { "comment on the line (or selection); sent with the review", comment },
  reply = { "reply to the thread on this line", reply },
  resolve = { "resolve / reopen the thread on this line", resolve },
  next_thread = { "next open thread", function(v) M.jump(v, 1) end },
  prev_thread = { "previous open thread", function(v) M.jump(v, -1) end },
  submit = { "submit the review: comment, approve or request changes", submit },
  browse = { "open the PR on GitHub", browse },
  conversation = { "the PR's conversation: description, comments and reviews", function(v) conversation(v) end },
  graph = { "the graph of this PR's whole stack (fetches someone else's branch first)", graph },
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
  if #st.pending > 0 then
    part("+ " .. #st.pending .. " pending", "RiftPRPending")
  end
  local drafts, prefix = 0, ("%s:%d:reply:"):format(st.repo.slug, st.number)
  for k in pairs(M.drafts) do
    if k:sub(1, #prefix) == prefix then
      drafts = drafts + 1
    end
  end
  if drafts > 0 then
    part(drafts .. " draft " .. (drafts == 1 and "reply" or "replies"), "RiftPRPending")
  end
  local talk = #M.timeline(st) - 1
  if talk > 0 then
    part(talk .. " in conversation", "RiftDim")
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
  local diff = config.options.keymaps.pr_diff or {}
  local function key(action, fallback)
    for lhs, a in pairs(km) do
      if a == action then
        return lhs
      end
    end
    -- Diff-only keys (like c) are "n <lhs>" there.
    for mode_lhs, a in pairs(diff) do
      local mode, lhs = mode_lhs:match("^(%a)%s+(.+)$")
      if mode == "n" and a == action then
        return lhs
      end
    end
    return fallback
  end
  return " " .. table.concat({ k("?", "keys"), k(key("comment", "c"), "comment"), k(key("next_thread", "]t"), "threads"), k(key("conversation", "C"), "conversation"), k(key("submit", "S"), "submit") }, "  ")
end

local function describe(name)
  local a = M.actions[name]
  return a and a[1] or require("rift.actions").describe(name)
end

function M.help_spec()
  return {
    groups = {
      { "Review", { "comment", "reply", "resolve", "next_thread", "prev_thread", "conversation", "submit", "browse", "graph" } },
      { "Files", { "select", "next_file", "prev_file", "toggle_tree", "goto_file", "copy_path" } },
      { "Revisions", { "next_commit", "prev_commit", "back", "toggle_merge_base", "history" } },
      { "View", { "refresh", "focus_panel", "close", "help" } },
    },
    scopes = { "pr_diff", "pr", "panel" },
    describe = describe,
    extra = {
      { "]c [c", "next / previous hunk (Vim)" },
      { "C then c", "comment on the PR itself (r quotes the one under the cursor)" },
    },
  }
end

function M.help(_)
  require("rift.help").open(nil, M.help_spec())
end

return M
