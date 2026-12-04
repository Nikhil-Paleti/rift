-- PR review with a fake `gh`: a shell script that logs every call (and its
-- stdin) and answers from JSON files the test writes.
local H = require("tests.helpers")
local api = vim.api

local FAKE_GH = [[#!/bin/sh
d="$RIFT_GH_DIR"
printf 'CALL %s\n' "$*" >> "$d/log"
case "$*" in
  *--input*) body=$(cat); printf '%s\n' "$body" >> "$d/log"; printf '%s' "$body" > "$d/input.json" ;;
esac
case "$*" in
  "repo view"*) cat "$d/repo.json" ;;
  *ReviewThread*) cat "$d/resolve.json" ;;
  *PRSearch*) cat "$d/list.json" ;;
  *graphql*) if [ -f "$d/slow" ]; then sleep 2; fi; cat "$d/pr.json" ;;
  *"/reviews"*)
    if [ -f "$d/review-fail" ]; then echo "gh: Validation Failed (HTTP 422)" >&2; exit 1; fi
    echo '{"id": 1}' ;;
  *"/replies"*) echo '{"id": 2}' ;;
  *"/issues/"*"/comments"*) echo '{"id": 3}' ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
]]

local function gh_dir()
  local d = H.tmpdir("gh")
  H.write(d, "gh", FAKE_GH)
  H.sh(d, "chmod +x gh && : > log")
  vim.env.RIFT_GH_DIR = d
  require("rift")._detect({ adapter = true }) -- set rift up first, so the fake gh below sticks
  require("rift.config").options.pr.gh = d .. "/gh"
  require("rift.gh").repos = {}
  H.write(d, "repo.json", vim.json.encode({ nameWithOwner = "acme/widget", url = "https://ghe.example.com/acme/widget" }))
  H.write(d, "resolve.json", '{"data": {"resolveReviewThread": {"thread": {"isResolved": true}}}}')
  return d
end

--- list.json: what the PR search answers, as GitHub's GraphQL search does.
local function write_list(d, prs, total)
  local nodes = {}
  for _, p in ipairs(prs) do
    nodes[#nodes + 1] = vim.tbl_extend("keep", p, {
      isDraft = false,
      state = "OPEN",
      body = "",
      updatedAt = "2026-11-30T10:00:00Z",
      reviewDecision = vim.NIL,
    })
  end
  H.write(d, "list.json", vim.json.encode({ data = { search = { issueCount = total or #nodes, nodes = nodes } } }))
end

local function comment(id, db, author, body)
  return { id = id, databaseId = db, author = { login = author }, body = body, createdAt = "2026-11-30T10:00:00Z" }
end

local function thread(id, opts)
  return {
    id = id,
    isResolved = opts.resolved or false,
    isOutdated = opts.outdated or false,
    path = opts.path,
    line = opts.line or vim.NIL,
    startLine = opts.start_line or vim.NIL,
    originalLine = opts.line or 1,
    diffSide = opts.side or "RIGHT",
    comments = { nodes = opts.comments },
  }
end

--- pr.json for PR #7: feature into main, as the git_repo helper builds them.
local function write_pr(d, dir, opts)
  opts = opts or {}
  local threads = opts.threads
    or {
      thread("T1", { path = "src/app.lua", line = 3, comments = { comment("C1", 101, "alice", "Why 2 and not 3?") } }),
      thread("T2", { path = "src/app.lua", line = 1, resolved = true, comments = { comment("C2", 102, "bob", "nit: blank line") } }),
      thread("T3", { path = "src/new.lua", line = 1, comments = { comment("C3", 103, "carol", "Does this need a test?") } }),
      thread("T4", { path = "src/app.lua", outdated = true, comments = { comment("C4", 104, "dave", "old") } }),
    }
  H.write(d, "pr.json", vim.json.encode({
    data = {
      viewer = { login = opts.viewer or "nikhil" },
      repository = {
        pullRequest = {
          number = 7,
          title = "Make run return 2",
          url = "https://ghe.example.com/acme/widget/pull/7",
          isDraft = false,
          state = "OPEN",
          body = "Fixes the count.",
          author = { login = opts.author or "alice" },
          baseRefName = "main",
          headRefName = "feature",
          baseRefOid = H.sh(dir, "git rev-parse main"),
          headRefOid = opts.head or H.sh(dir, "git rev-parse feature"),
          reviewDecision = "REVIEW_REQUIRED",
          createdAt = "2026-11-28T09:00:00Z",
          reviewThreads = { nodes = threads },
          comments = { nodes = opts.comments or {
            { id = "IC1", databaseId = 201, author = { login = "bob" }, body = "Looks close.\nCan we ship it Friday?", createdAt = "2026-11-29T10:00:00Z" },
          } },
          reviews = { nodes = opts.reviews or {
            { id = "R1", state = "APPROVED", body = "LGTM once the test passes", submittedAt = "2026-11-30T09:00:00Z", author = { login = "carol" }, comments = { totalCount = 1 } },
            { id = "R2", state = "COMMENTED", body = "", submittedAt = "2026-11-29T12:00:00Z", author = { login = "dave" }, comments = { totalCount = 2 } },
            { id = "R3", state = "PENDING", body = "draft", submittedAt = vim.NIL, author = { login = "nikhil" }, comments = { totalCount = 0 } },
          } },
        },
      },
    },
  }))
end

local function calls(d)
  return H.read(d, "log")
end

--- Wait for rift's note `note` (the request finished), then the JSON body of
--- the last gh call that sent one.
local function sent(d, note)
  local ok = vim.wait(10000, function()
    for _, n in ipairs(H.notes) do
      if n:find(note, 1, true) then
        return true
      end
    end
  end, 10)
  local log = calls(d)
  assert(ok, ("no %q note\nnotes: %s\ngh log:\n%s"):format(note, table.concat(H.notes, " | "), log))
  local raw = vim.fn.filereadable(d .. "/input.json") == 1 and H.read(d, "input.json") or ""
  local okj, body = pcall(vim.json.decode, raw)
  assert(okj, ("gh got no JSON body (%q)\ngh log:\n%s"):format(raw, log))
  return body, log
end

local function open_pr(dir, d, n)
  vim.cmd("cd " .. vim.fn.fnameescape(dir))
  vim.cmd("RiftPR " .. (n or 7))
  H.settle()
  local v = H.view()
  assert(v and v.spec and v.spec.pr, "the PR did not open\n" .. table.concat(H.notes, "\n") .. "\n" .. calls(d))
  return v
end

--- Every virtual line drawn by rift's PR namespace on `buf`, as text.
local function virt_text(buf)
  local out = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, require("rift.pr").ns, 0, -1, { details = true })) do
    local d = m[4]
    if d.sign_text then
      out[#out + 1] = ("sign %d %s"):format(m[2] + 1, vim.trim(d.sign_text))
    end
    for _, vl in ipairs(d.virt_lines or {}) do
      local s = {}
      for _, chunk in ipairs(vl) do
        s[#s + 1] = chunk[1]
      end
      out[#out + 1] = table.concat(s)
    end
  end
  return table.concat(out, "\n")
end

--- What `win` shows, top to bottom, one entry per screen row: the diff's filler
--- as "~" (rift's rows drawn to look like it too), rift's comment lines as
--- their text ("" for a blank band) and the buffer's own lines as "|" and the line.
local function screen_rows(win)
  local buf = api.nvim_win_get_buf(win)
  local above, below = {}, {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(buf, require("rift.pr").ns, 0, -1, { details = true })) do
    local d = m[4]
    local at = d.virt_lines_above and above or below
    for _, vl in ipairs(d.virt_lines or {}) do
      local s = {}
      for _, chunk in ipairs(vl) do
        s[#s + 1] = chunk[2] == "DiffDelete" and "~" or chunk[1]
      end
      at[m[2] + 1] = at[m[2] + 1] or {}
      table.insert(at[m[2] + 1], table.concat(s))
    end
  end
  local out = {}
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  api.nvim_win_call(win, function()
    for l = 1, #lines + 1 do
      vim.list_extend(out, above[l] or {})
      for _ = 1, vim.fn.diff_filler(l) do
        out[#out + 1] = "~"
      end
      if lines[l] then
        out[#out + 1] = "|" .. lines[l]
      end
      vim.list_extend(out, below[l] or {})
    end
  end)
  return out
end

--- The first row of `rows` that holds `text`.
local function row_of(rows, text)
  for i, r in ipairs(rows) do
    if r:find(text, 1, true) then
      return i
    end
  end
  error(("%q isn't on screen:\n%s"):format(text, table.concat(rows, "\n")))
end

--- The right-aligned text on the panel's rows (thread counts, +/-).
local function panel_right(v)
  local out = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(v.panel_buf, require("rift.panel").ns, 0, -1, { details = true })) do
    for _, chunk in ipairs(m[4].virt_text or {}) do
      out[#out + 1] = chunk[1]
    end
  end
  return table.concat(out, " ")
end

local function open_file(v, name)
  H.goto_row(v, name)
  H.keys("<CR>")
end

--- Pick the vim.ui.select item whose text contains `want` in `fn`.
local function choose(want, fn)
  local real = vim.ui.select
  local seen = {}
  vim.ui.select = function(items, _, cb)
    for _, it in ipairs(items) do
      seen[#seen + 1] = it.text
    end
    for _, it in ipairs(items) do
      if it.text:find(want, 1, true) then
        return cb(it)
      end
    end
    cb(nil)
  end
  local ok, err = pcall(fn)
  vim.ui.select = real
  if not ok then
    error(err, 2)
  end
  return seen
end

--- Type `text` into the open comment editor and send it with <C-s>.
local function write_and_send(text)
  local c = require("rift.pr").composer
  assert(c, "no comment editor open")
  vim.cmd("stopinsert")
  api.nvim_buf_set_lines(c.buf, 0, -1, false, vim.split(text, "\n"))
  api.nvim_set_current_win(c.win)
  H.keys("<C-s>")
end

local function reset_gh()
  require("rift.config").options.pr.gh = "gh"
  require("rift.gh").repos = {}
  vim.env.RIFT_GH_DIR = nil
  require("rift.config").options.pr.limit = 50
end

return {
  {
    ":RiftPR 7 opens the PR against its merge base, asking the repo's own host",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      local v = open_pr(dir, d)
      H.eq("git", v.adapter.kind)
      H.eq({ "A src/new.lua", "M src/app.lua", "R docs/manual.md <- docs/guide.md" }, H.paths(v))
      local panel = H.panel_lines(v)
      H.contains(panel, "PR #7")
      H.contains(panel, "Make run return 2")
      H.contains(panel, "alice · feature → main")
      H.contains(panel, "● 2 open")
      H.contains(panel, "✓ 1 resolved")
      H.contains(panel, "1 outdated")
      -- The bar names c, so you know how to start a comment.
      local bar = require("rift.pr").winbar(v):gsub("%%#%w+#", "")
      H.contains(bar, "? keys  c comment  ]t threads  C conversation  S submit")
      local log = calls(d)
      H.contains(log, "CALL repo view --json nameWithOwner,url")
      H.contains(log, "CALL api --hostname ghe.example.com graphql")
      H.contains(log, "number=7")
      H.not_contains(log, "github.com/", "never talks to github.com for an Enterprise repo")
      reset_gh()
    end,
  },
  {
    "threads show inline on the diff; resolved ones fold to a line, outdated ones stay off",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      local v = open_pr(dir, d)
      open_file(v, "app.lua")
      local text = virt_text(api.nvim_win_get_buf(v.wins.right))
      H.contains(text, "sign 3 ●")
      H.contains(text, "alice · ")
      H.contains(text, "Why 2 and not 3?")
      H.contains(text, "r reply  R resolve")
      H.contains(text, "sign 1 ✓")
      H.contains(text, "✓ resolved · bob: nit")
      H.not_contains(text, "old", "outdated threads aren't drawn")
      H.eq("", vim.trim(virt_text(api.nvim_win_get_buf(v.wins.left))), "only a blank band on the base side")
      H.contains(panel_right(v), "●1")
      reset_gh()
    end,
  },
  {
    "a comment leaves a blank band on the other side, so both sides stay lined up",
    function()
      local dir, d = H.git_repo(), gh_dir()
      -- Two lines added above the commented one, so the diff has filler too.
      H.write(dir, "src/app.lua", "local M = {}\n-- one\n-- two\nfunction M.run()\n  return 2\nend\nreturn M\n")
      H.sh(dir, "git commit -qm f4 -- src/app.lua")
      write_pr(d, dir, {
        threads = {
          thread("T1", { path = "src/app.lua", line = 5, comments = { comment("C1", 101, "alice", "Why 2?"), comment("C2", 102, "bob", "Because.") } }),
          thread("T2", { path = "src/app.lua", line = 7, resolved = true, comments = { comment("C3", 103, "bob", "nit: last line") } }),
          thread("T3", { path = "src/app.lua", line = 1, side = "LEFT", comments = { comment("C4", 104, "carol", "Old header") } }),
        },
      })
      local v = open_pr(dir, d)
      open_file(v, "app.lua")
      local left, right = screen_rows(v.wins.left), screen_rows(v.wins.right)
      local both = "left:\n" .. table.concat(left, "\n") .. "\nright:\n" .. table.concat(right, "\n")
      for _, text in ipairs({ "|function M.run()", "|end", "|return M" }) do
        H.eq(row_of(left, text), row_of(right, text), text .. " is on the same row on both sides\n" .. both)
      end
      H.eq(#left, #right, "both sides are as tall\n" .. both)
      for _, text in ipairs({ "Why 2?", "Because.", "✓ resolved · bob" }) do
        H.eq("", left[row_of(right, text)], text .. " faces a blank line\n" .. both)
      end
      -- A thin rule sits between the two replies, and faces a blank line too.
      local rule = row_of(right, "╌╌╌╌")
      H.ok(rule and rule > row_of(right, "Why 2?") and rule < row_of(right, "Because."), "a rule between the replies\n" .. both)
      H.eq("", left[rule], "the rule faces a blank line\n" .. both)
      H.eq("", right[row_of(left, "Old header")], "the left side's comment faces a blank line too\n" .. both)
      reset_gh()
    end,
  },
  {
    "a comment on added lines faces filler on the other side, so the whole block lines up",
    function()
      local dir, d = H.git_repo(), gh_dir()
      H.write(dir, "src/app.lua", "local M = {}\n-- one\n-- two\n-- three\nfunction M.run()\n  return 2\nend\nreturn M\n")
      H.sh(dir, "git commit -qm f4 -- src/app.lua")
      write_pr(d, dir, {
        threads = {
          thread("T1", { path = "src/app.lua", line = 3, comments = { comment("C1", 101, "alice", "Why two?"), comment("C2", 102, "bob", "Two is plenty.") } }),
        },
      })
      local v = open_pr(dir, d)
      open_file(v, "app.lua")
      local left, right = screen_rows(v.wins.left), screen_rows(v.wins.right)
      local both = "left:\n" .. table.concat(left, "\n") .. "\nright:\n" .. table.concat(right, "\n")
      local first, last = row_of(right, "|-- one"), row_of(right, "|-- three")
      H.eq(row_of(right, "|-- two") + 1, row_of(right, "alice"), "the comment hangs under its line\n" .. both)
      for i = first, last do
        H.eq("~", left[i], ("row %d of the added block faces filler\n"):format(i) .. both)
      end
      for _, text in ipairs({ "|local M = {}", "|function M.run()", "|return M" }) do
        H.eq(row_of(left, text), row_of(right, text), text .. " is on the same row on both sides\n" .. both)
      end
      H.eq(#left, #right, "both sides are as tall\n" .. both)
      reset_gh()
    end,
  },
  {
    "]t and [t go from thread to thread across files",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      local v = open_pr(dir, d)
      api.nvim_set_current_win(v.wins.panel)
      H.keys("]t")
      H.eq("src/app.lua", v.files[v.current].path)
      H.eq(v.wins.right, api.nvim_get_current_win())
      H.eq(3, api.nvim_win_get_cursor(0)[1])
      H.keys("]t")
      H.eq("src/new.lua", v.files[v.current].path)
      H.eq(1, api.nvim_win_get_cursor(0)[1])
      H.keys("]t")
      H.eq("src/app.lua", v.files[v.current].path, "wraps around")
      H.keys("[t")
      H.eq("src/new.lua", v.files[v.current].path)
      reset_gh()
    end,
  },
  {
    "c adds a pending comment and S submits it with the review in one call",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      local v = open_pr(dir, d)
      open_file(v, "app.lua")
      api.nvim_set_current_win(v.wins.right)
      api.nvim_win_set_cursor(v.wins.right, { 4, 0 })
      H.keys("c")
      write_and_send("Return a named constant here")
      local st = v.spec.pr
      H.eq(1, #st.pending)
      H.eq({ path = "src/app.lua", side = "RIGHT", line = 4, body = "Return a named constant here" }, st.pending[1])
      H.contains(virt_text(api.nvim_win_get_buf(v.wins.right)), "pending")
      H.contains(H.panel_lines(v), "+ 1 pending")
      H.not_contains(calls(d), "/reviews", "nothing sent before the review")
      api.nvim_set_current_win(v.wins.right)
      local seen = choose("Request changes", function()
        H.keys("S")
      end)
      H.eq(3, #seen, "comment, approve and request changes on someone else's PR")
      write_and_send("Please use a constant")
      local body, log = sent(d, "review submitted")
      H.contains(log, "CALL api --hostname ghe.example.com --method POST repos/acme/widget/pulls/7/reviews --input -")
      H.eq("REQUEST_CHANGES", body.event)
      H.eq("Please use a constant", body.body)
      H.eq(H.sh(dir, "git rev-parse feature"), body.commit_id)
      H.eq({ { path = "src/app.lua", line = 4, side = "RIGHT", body = "Return a named constant here" } }, body.comments)
      H.eq(0, #st.pending)
      H.contains(H.notes, "review submitted: request changes, 1 comment")
      reset_gh()
    end,
  },
  {
    "c in visual mode comments on the selected lines",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir, { threads = {} })
      local v = open_pr(dir, d)
      open_file(v, "app.lua")
      api.nvim_set_current_win(v.wins.right)
      api.nvim_win_set_cursor(v.wins.right, { 2, 0 })
      H.keys("Vjc")
      write_and_send("These two")
      H.eq({ path = "src/app.lua", side = "RIGHT", line = 3, start_line = 2, body = "These two" }, v.spec.pr.pending[1])
      reset_gh()
    end,
  },
  {
    "c says no on a line GitHub won't take a comment on",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir, { threads = {} })
      local v = open_pr(dir, d)
      open_file(v, "manual.md")
      api.nvim_set_current_win(v.wins.right)
      H.keys("c")
      H.eq(nil, require("rift.pr").composer)
      H.contains(H.notes, "GitHub only takes comments on changed lines")
      reset_gh()
    end,
  },
  {
    "a review GitHub turns down keeps the pending comments",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir, { threads = {} })
      H.write(d, "review-fail", "")
      local v = open_pr(dir, d)
      open_file(v, "app.lua")
      api.nvim_set_current_win(v.wins.right)
      api.nvim_win_set_cursor(v.wins.right, { 3, 0 })
      H.keys("c")
      write_and_send("hmm")
      choose("Approve", function()
        H.keys("S")
      end)
      write_and_send("")
      H.eq(1, #v.spec.pr.pending)
      H.contains(H.notes, "GitHub didn't take the review: Validation Failed (HTTP 422) (your pending comment is kept)")
      reset_gh()
    end,
  },
  {
    "on your own PR the review can only comment",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir, { viewer = "alice", author = "alice" })
      local v = open_pr(dir, d)
      api.nvim_set_current_win(v.wins.panel)
      local seen = choose("nothing", function()
        H.keys("S")
      end)
      H.eq(1, #seen)
      H.contains(seen[1], "Comment")
      reset_gh()
    end,
  },
  {
    "r replies to the thread on the line and R resolves it",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      local v = open_pr(dir, d)
      open_file(v, "app.lua")
      api.nvim_set_current_win(v.wins.right)
      api.nvim_win_set_cursor(v.wins.right, { 3, 0 })
      H.keys("r")
      write_and_send("Because the spec says 2")
      local body, log = sent(d, "replied")
      H.eq("Because the spec says 2", body.body)
      H.contains(log, "CALL api --hostname ghe.example.com --method POST repos/acme/widget/pulls/7/comments/101/replies --input -")
      H.contains(log, '{"body":"Because the spec says 2"}')
      -- GitHub now has T1 resolved: the redraw shows it folded.
      write_pr(d, dir, {
        threads = {
          thread("T1", { path = "src/app.lua", line = 3, resolved = true, comments = { comment("C1", 101, "alice", "Why 2 and not 3?") } }),
        },
      })
      api.nvim_set_current_win(v.wins.right)
      api.nvim_win_set_cursor(v.wins.right, { 3, 0 })
      H.keys("R")
      log = calls(d)
      H.contains(log, "resolveReviewThread")
      H.contains(log, "id=T1")
      H.contains(H.notes, "thread resolved")
      H.contains(virt_text(api.nvim_win_get_buf(v.wins.right)), "✓ resolved · alice")
      reset_gh()
    end,
  },
  {
    "a reply or resolve shows at once, and the PR is fetched again behind it",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      local v = open_pr(dir, d)
      open_file(v, "app.lua")
      local pr, util = require("rift.pr"), require("rift.util")
      local buf = api.nvim_win_get_buf(v.wins.right)
      local function on_t1()
        api.nvim_set_current_win(v.wins.right)
        api.nvim_win_set_cursor(v.wins.right, { 3, 0 })
      end
      local function noted(note)
        for _, n in ipairs(H.notes) do
          if n:find(note, 1, true) then
            return true
          end
        end
      end
      -- GitHub takes 2s to send the whole PR back, as on a big PR.
      H.write(d, "slow", "")
      on_t1()
      H.keys("r")
      local c = pr.composer
      assert(c, "no reply editor open")
      vim.cmd("stopinsert")
      api.nvim_buf_set_lines(c.buf, 0, -1, false, { "Spec says 2" })
      c.submit()
      assert(vim.wait(5000, function()
        return pr.composer == nil and noted("replied")
      end, 10), "the reply editor didn't close\nnotes: " .. table.concat(H.notes, " | "))
      local shown = virt_text(buf)
      H.contains(shown, "Spec says 2")
      H.contains(shown, "nikhil")
      assert(util.pending > 0, "the PR should still be fetching behind the reply")
      -- By the time that fetch answers, GitHub has the reply too.
      write_pr(d, dir, {
        threads = {
          thread("T1", { path = "src/app.lua", line = 3, comments = { comment("C1", 101, "alice", "Why 2 and not 3?"), comment("C9", 109, "nikhil", "Spec says 2") } }),
        },
      })
      H.settle()
      H.contains(virt_text(buf), "Spec says 2")
      H.contains(calls(d), "graphql")

      -- Resolve flips the thread at once too.
      on_t1()
      pr.run("resolve")
      assert(vim.wait(5000, function()
        return noted("thread resolved")
      end, 10), "no resolve note\nnotes: " .. table.concat(H.notes, " | "))
      H.contains(virt_text(buf), "✓ resolved · alice")
      assert(util.pending > 0, "the PR should still be fetching behind the resolve")
      write_pr(d, dir, {
        threads = {
          thread("T1", { path = "src/app.lua", line = 3, resolved = true, comments = { comment("C1", 101, "alice", "Why 2 and not 3?"), comment("C9", 109, "nikhil", "Spec says 2") } }),
        },
      })
      H.settle()
      H.contains(virt_text(buf), "✓ resolved · alice")
      H.sh(d, "rm -f slow")
      reset_gh()
    end,
  },
  {
    ":RiftPR with no number lists your open PRs to pick from",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      write_list(d, {
        { number = 7, title = "Make run return 2", author = { login = "alice" }, headRefName = "feature", baseRefName = "main" },
        { number = 5, title = "Docs", author = { login = "bob" }, headRefName = "docs", baseRefName = "main", isDraft = true },
      })
      vim.cmd("cd " .. vim.fn.fnameescape(dir))
      local seen = choose("#7", function()
        vim.cmd("RiftPR")
        H.settle()
      end)
      H.settle()
      H.eq(6, #seen) -- 2 PRs, search, then the 3 other views
      H.contains(seen[2], "Docs")
      H.contains(seen[3], "⌕ Search all PRs…")
      H.contains(seen[4], "→ Mine closed")
      H.contains(seen[2], "draft")
      -- GitHub filters and sorts: one search, never the whole PR list.
      H.contains(calls(d), "q=repo:acme/widget is:pr is:open author:@me sort:updated-desc")
      H.contains(calls(d), "first=50")
      H.ok(H.view() and H.view().spec.pr, "picking opened the PR")
      reset_gh()
    end,
  },
  {
    "jj: 2 in a PR opens the graph of its whole stack",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir, d = H.jj_repo(), gh_dir()
      write_pr(d, dir) -- #7: main <- feature, your own bookmark here
      local v = open_pr(dir, d)
      api.nvim_set_current_win(v.wins.panel)
      H.keys("2")
      H.settle()
      local l = require("rift.log").get()
      H.ok(l, "the graph opened")
      H.contains(l.revs, 'trunk()..bookmarks(exact:"feature")')
      H.contains(l.revs, 'descendants(bookmarks(exact:"feature"))')
      H.contains(table.concat(H.log_lines(l), "\n"), "f3")
    end,
  },
  {
    "jj: 2 on a fork's PR whose branch has the same name as yours graphs the PR's head, not your bookmark",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir, d = H.jj_repo(), gh_dir()
      local bare = H.bare_remote(dir, true)
      H.sh(dir, "git push -q origin main")
      -- The fork's commit reaches us only as GitHub's refs/pull/7/head.
      local other = H.tmpdir("fork")
      H.sh(other, "git clone -q " .. bare .. " w && cd w && git config commit.gpgsign false && git checkout -q main")
      H.write(other, "w/fork.txt", "fork\n")
      H.sh(other .. "/w", "git add fork.txt && git -c user.name=x -c user.email=x@example.com commit -qm fork-work && git push -q origin HEAD:refs/pull/7/head")
      local head = H.sh(other .. "/w", "git rev-parse HEAD")
      write_pr(d, dir, { head = head, threads = {} }) -- head branch "feature", like your bookmark
      local v = open_pr(dir, d)
      api.nvim_set_current_win(v.wins.panel)
      H.keys("2")
      H.settle()
      local l = require("rift.log").get()
      H.ok(l, "the graph opened")
      H.contains(l.revs, 'exact:"pr/7"')
      H.not_contains(l.revs, 'trunk()..bookmarks(exact:"feature")')
      H.contains(table.concat(H.log_lines(l), "\n"), "fork-work")
      reset_gh()
    end,
  },
  {
    "pending comments and unfinished replies are kept: shown, counted, and back after a restart",
    function()
      local pr = require("rift.pr")
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      local v = open_pr(dir, d)
      open_file(v, "app.lua")
      api.nvim_set_current_win(v.wins.right)
      api.nvim_win_set_cursor(v.wins.right, { 4, 0 })
      H.keys("c")
      write_and_send("Return a named constant here")
      -- Start a reply on T1 (line 3), then close the box without posting.
      api.nvim_set_current_win(v.wins.right)
      api.nvim_win_set_cursor(v.wins.right, { 3, 0 })
      H.keys("r")
      local c = pr.composer
      assert(c, "no reply editor open")
      vim.cmd("stopinsert")
      api.nvim_buf_set_lines(c.buf, 0, -1, false, { "half a reply" })
      api.nvim_set_current_win(c.win)
      H.keys("q")
      H.settle()
      H.not_contains(calls(d), "/replies", "nothing posted")
      H.contains(virt_text(api.nvim_win_get_buf(v.wins.right)), "draft reply")
      H.contains(H.panel_lines(v), "+ 1 pending")
      H.contains(H.panel_lines(v), "1 draft reply")
      -- A restart: nothing in memory, the PR opened again.
      vim.cmd("RiftClose")
      pr.drafts = {}
      v = open_pr(dir, d)
      H.eq(1, #v.spec.pr.pending)
      H.eq("Return a named constant here", v.spec.pr.pending[1].body)
      H.contains(H.panel_lines(v), "1 draft reply")
      open_file(v, "app.lua")
      H.contains(virt_text(api.nvim_win_get_buf(v.wins.right)), "half a reply")
    end,
  },
  {
    "emptying a draft reply and closing the box deletes the draft, on disk too",
    function()
      local pr = require("rift.pr")
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      local v = open_pr(dir, d)
      open_file(v, "app.lua")
      local function reply(lines)
        api.nvim_set_current_win(v.wins.right)
        api.nvim_win_set_cursor(v.wins.right, { 3, 0 })
        H.keys("r")
        local c = pr.composer
        assert(c, "no reply editor open")
        vim.cmd("stopinsert")
        if lines then
          api.nvim_buf_set_lines(c.buf, 0, -1, false, lines)
        end
        api.nvim_set_current_win(c.win)
        return c
      end
      reply({ "half a reply" })
      H.keys("q")
      H.settle()
      H.contains(H.panel_lines(v), "1 draft reply")
      local c = reply()
      H.eq({ "half a reply" }, api.nvim_buf_get_lines(c.buf, 0, -1, false))
      api.nvim_buf_set_lines(c.buf, 0, -1, false, { "" })
      H.keys("q")
      H.settle()
      H.not_contains(H.panel_lines(v), "draft repl")
      H.not_contains(virt_text(api.nvim_win_get_buf(v.wins.right)), "draft reply")
      -- A restart: nothing comes back.
      vim.cmd("RiftClose")
      pr.drafts = {}
      v = open_pr(dir, d)
      H.not_contains(H.panel_lines(v), "draft repl")
    end,
  },
  {
    "pending comments kept from before the PR got new commits stay on the commit they were written on",
    function()
      local pr = require("rift.pr")
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      local v = open_pr(dir, d)
      open_file(v, "app.lua")
      api.nvim_set_current_win(v.wins.right)
      api.nvim_win_set_cursor(v.wins.right, { 4, 0 })
      H.keys("c")
      write_and_send("Return a named constant here")
      H.settle()
      local old = H.sh(dir, "git rev-parse feature")
      -- A restart, and meanwhile the PR got a new commit.
      vim.cmd("RiftClose")
      pr.drafts = {}
      H.sh(dir, "git checkout -q feature && git commit -q --allow-empty -m more")
      write_pr(d, dir, { threads = {} })
      H.ok(H.sh(dir, "git rev-parse feature") ~= old, "the PR moved on")
      v = open_pr(dir, d)
      H.eq(1, #v.spec.pr.pending)
      H.eq(old, v.spec.pr.head, "shown on the commit the comment was written on")
      H.contains(table.concat(H.notes, "\n"), "has new commits since you wrote your 1 pending comments")
    end,
  },
  {
    "the PR list's other views are rows at the end without snacks",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      write_list(d, {
        { number = 7, title = "Make run return 2", author = { login = "alice" }, headRefName = "feature", baseRefName = "main", reviewDecision = "APPROVED" },
      })
      vim.cmd("cd " .. vim.fn.fnameescape(dir))
      local real, rounds = vim.ui.select, {}
      local wants = { "→ Review requests", "#7" }
      vim.ui.select = function(items, opts, cb)
        local texts = {}
        for _, it in ipairs(items) do
          texts[#texts + 1] = it.text
        end
        rounds[#rounds + 1] = { title = opts.prompt, texts = texts }
        local want = table.remove(wants, 1)
        for _, it in ipairs(items) do
          if want and it.text:find(want, 1, true) then
            return cb(it)
          end
        end
        cb(nil)
      end
      local ok, err = pcall(function()
        vim.cmd("RiftPR")
        H.settle()
        H.settle()
      end)
      vim.ui.select = real
      assert(ok, err)
      H.eq(2, #rounds)
      H.contains(rounds[1].title, "[Mine open]")
      H.contains(rounds[2].title, "[Review requests]")
      H.contains(calls(d), "is:open user-review-requested:@me sort:updated-desc")
      H.contains(rounds[1].texts[1], "✓ approved")
      H.not_contains(rounds[1].texts[1], "alice") -- your own views leave your name out
      H.contains(rounds[2].texts[1], "alice")
      H.contains(rounds[2].texts[3], "→ Mine open")
      H.ok(H.view() and H.view().spec.pr, "picking opened the PR")
      reset_gh()
    end,
  },
  {
    ":RiftPR review opens the list on review requests; an unknown list warns",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_list(d, {}, 0)
      local captured
      _G.Snacks = { picker = { pick = function(opts)
        captured = opts
      end } }
      local ok, err = pcall(function()
        vim.cmd("cd " .. vim.fn.fnameescape(dir))
        vim.cmd("RiftPR review")
        H.settle()
        H.contains(captured.title, "[Review requests]")
        H.contains(calls(d), "is:open user-review-requested:@me sort:updated-desc")
        H.not_contains(calls(d), "author:@me")
        H.contains(captured.items[1].text, "Nobody is waiting on your review")
        captured = nil
        vim.cmd("RiftPR nope")
        H.settle()
        H.eq(nil, captured)
        H.contains(table.concat(H.notes, " | "), "nope is not a number or a list (mine, closed, review, all)")
        H.eq({ "review" }, vim.fn.getcompletion("RiftPR re", "cmdline"))
      end)
      _G.Snacks = nil
      reset_gh()
      assert(ok, err)
    end,
  },
  {
    "in snacks, Tab and S-Tab switch the PR list's views in the open picker",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_list(d, {}, 0)
      local captured, opened = nil, 0
      _G.Snacks = { picker = { pick = function(opts)
        captured, opened = opts, opened + 1
      end } }
      local ok, err = pcall(function()
        vim.cmd("cd " .. vim.fn.fnameescape(dir))
        vim.cmd("RiftPR")
        H.settle()
        H.contains(captured.title, "Pull requests · acme/widget   [Mine open]  Mine closed")
        H.eq(1, #captured.items)
        H.contains(captured.items[1].text, "You have no open PRs here")
        local function press(lhs)
          local name = captured.win.input.keys[lhs][1]
          H.eq(captured.win.input.keys[lhs], captured.win.list.keys[lhs])
          captured.actions[name].action(H.fake_picker(captured, nil))
          vim.wait(50)
          H.settle()
        end
        press("<S-Tab>")
        H.contains(captured.title, "[All open]")
        H.contains(calls(d), "q=repo:acme/widget is:pr is:open sort:updated-desc")
        write_list(d, {
          { number = 9, title = "Old fix", author = { login = "nikhil" }, headRefName = "a", baseRefName = "main", state = "MERGED" },
        }, 30)
        press("<Tab>")
        press("<Tab>")
        H.contains(captured.title, "[Mine closed]")
        H.contains(calls(d), "is:closed author:@me")
        H.contains(captured.items[1].text, "merged")
        H.contains(captured.items[2].text, "29 more")
        -- One picker the whole time, and a list already loaded shows again without asking GitHub.
        H.eq(1, opened)
        local asked = #vim.split(calls(d), "\n")
        press("<S-Tab>")
        H.contains(captured.title, "[Mine open]")
        H.contains(captured.items[1].text, "You have no open PRs here")
        H.eq(asked, #vim.split(calls(d), "\n"))
      end)
      _G.Snacks = nil
      reset_gh()
      assert(ok, err)
    end,
  },
  {
    "in snacks, C-s searches GitHub for what's typed; a number opens that PR",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      write_list(d, {
        { number = 3, title = "Fix flaky retry", author = { login = "bob" }, headRefName = "retry", baseRefName = "main", state = "CLOSED" },
      })
      local captured
      _G.Snacks = { picker = { pick = function(opts)
        captured = opts
      end } }
      local ok, err = pcall(function()
        vim.cmd("cd " .. vim.fn.fnameescape(dir))
        vim.cmd("RiftPR")
        H.settle()
        local function press(lhs, text)
          local name = captured.win.input.keys[lhs][1]
          captured.actions[name].action(H.fake_picker(captured, text))
          vim.wait(50)
          H.settle()
        end
        local fp = H.fake_picker(captured, "  label:bug flaky ")
        captured.actions[captured.win.input.keys["<C-s>"][1]].action(fp)
        vim.wait(50)
        H.settle()
        H.eq("", fp.input:get(), "the search box is emptied so it doesn't filter the results")
        H.contains(calls(d), "q=repo:acme/widget is:pr label:bug flaky sort:updated-desc")
        H.contains(captured.title, "Search: label:bug flaky")
        H.contains(captured.items[1].text, "closed")
        H.contains(captured.items[1].text, "bob") -- anyone's PRs, so authors show
        press("<S-Tab>")
        H.contains(captured.title, "[All open]")
        press("<C-s>", "#7")
        H.ok(H.view() and H.view().spec.pr, "a PR number opens that PR")
      end)
      _G.Snacks = nil
      reset_gh()
      assert(ok, err)
    end,
  },
  {
    "without snacks, the search row asks what to search for",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_list(d, {}, 0)
      vim.cmd("cd " .. vim.fn.fnameescape(dir))
      local real_select, real_input = vim.ui.select, vim.ui.input
      local titles, wants = {}, { "⌕ Search all PRs…" }
      vim.ui.select = function(items, opts, cb)
        titles[#titles + 1] = opts.prompt
        local want = table.remove(wants, 1)
        for _, it in ipairs(items) do
          if want and it.text:find(want, 1, true) then
            return cb(it)
          end
        end
        cb(nil)
      end
      vim.ui.input = function(opts, cb)
        H.eq("Search PRs on GitHub: ", opts.prompt)
        cb("is:merged planner")
      end
      local ok, err = pcall(function()
        vim.cmd("RiftPR")
        H.settle()
        H.settle()
      end)
      vim.ui.select, vim.ui.input = real_select, real_input
      assert(ok, err)
      H.eq(2, #titles)
      H.contains(titles[2], "Search: is:merged planner")
      H.contains(calls(d), "q=repo:acme/widget is:pr is:merged planner sort:updated-desc")
      reset_gh()
    end,
  },
  {
    "the PR search is one capped GitHub query, read into rows",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_list(d, {
        { number = 9, title = "Merged one", author = { login = "nikhil" }, headRefName = "a", baseRefName = "main", state = "MERGED", reviewDecision = "APPROVED" },
        { number = 8, title = "Needs work", author = vim.NIL, headRefName = "b", baseRefName = "main", reviewDecision = "CHANGES_REQUESTED" },
        { title = "an issue the search let through" },
      }, 120)
      require("rift.config").options.pr.limit = 500
      local repo = { host = "ghe.example.com", owner = "acme", name = "widget", slug = "acme/widget" }
      local got, total
      require("rift.util").spawn(function()
        got, total = require("rift.gh").search(dir, repo, "  author:@me   is:closed ")
      end)
      H.settle()
      H.eq(2, #got)
      H.eq(120, total)
      H.eq({ 9, "merged", "approved", "nikhil" }, { got[1].number, got[1].state, got[1].review, got[1].author })
      H.eq({ 8, "open", "changes", "ghost" }, { got[2].number, got[2].state, got[2].review, got[2].author })
      H.contains(calls(d), "--hostname ghe.example.com graphql")
      H.contains(calls(d), "q=repo:acme/widget is:pr author:@me is:closed sort:updated-desc")
      H.contains(calls(d), "first=100") -- GitHub's most per page
      reset_gh()
    end,
  },
  {
    "a PR whose commits aren't here yet is fetched into refs/rift/pr",
    function()
      local dir, d = H.git_repo(), gh_dir()
      -- The PR lives only on the remote, as refs/pull/7/head.
      local remote = H.tmpdir("remote") .. "/r.git"
      H.sh(dir, "git clone -q --bare . " .. remote)
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. remote .. " w && cd w && git config commit.gpgsign false && git checkout -q feature")
      H.write(other, "w/src/app.lua", "local M = {}\nfunction M.run()\n  return 9\nend\nreturn M\n")
      H.sh(other .. "/w", "git -c user.name=x -c user.email=x@example.com commit -qam remote-only && git push -q origin HEAD:refs/pull/7/head")
      local head = H.sh(other .. "/w", "git rev-parse HEAD")
      H.sh(dir, "git remote set-url origin " .. remote)
      write_pr(d, dir, { head = head, threads = {} })
      H.not_contains(H.sh(dir, "git cat-file -t " .. head .. " 2>&1 || true"), "commit")
      local v = open_pr(dir, d)
      H.eq(head, H.sh(dir, "git rev-parse refs/rift/pr/7/head"))
      H.eq(head, v.resolved.right)
      reset_gh()
    end,
  },
  {
    "C shows the PR's conversation: description, comments and review summaries",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      local v = open_pr(dir, d)
      H.contains(H.panel_lines(v), "2 in conversation")
      api.nvim_set_current_win(v.wins.panel)
      H.keys("C")
      local pr = require("rift.pr")
      local c = pr.conversation
      assert(c, "no conversation window")
      H.eq(c.win, api.nvim_get_current_win())
      local text = table.concat(api.nvim_buf_get_lines(c.buf, 0, -1, false), "\n")
      H.contains(text, "#7 Make run return 2")
      H.contains(text, "alice opened the PR")
      H.contains(text, "Fixes the count.")
      H.contains(text, "bob commented")
      H.contains(text, "Can we ship it Friday?")
      H.contains(text, "carol approved · 1 code comment")
      H.contains(text, "LGTM once the test passes")
      H.not_contains(text, "dave", "a review that is only code comments stays inline")
      H.not_contains(text, "draft", "your unsubmitted review isn't shown")
      -- Oldest first after the description: bob, then carol.
      assert(text:find("bob commented", 1, true) < text:find("carol approved", 1, true), "out of order")
      H.keys("]]") -- the description
      H.keys("]]")
      H.eq("bob commented", api.nvim_get_current_line():match("bob commented"))
      H.keys("q")
      H.eq(nil, pr.conversation)
      -- C works from the diff windows too.
      open_file(v, "app.lua")
      api.nvim_set_current_win(v.wins.right)
      H.keys("C")
      assert(pr.conversation, "C in the diff opens the conversation")
      H.keys("q")
      reset_gh()
    end,
  },
  {
    "c in the conversation comments on the PR itself; r quotes the comment under the cursor",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      local v = open_pr(dir, d)
      local pr = require("rift.pr")
      api.nvim_set_current_win(v.wins.panel)
      H.keys("C")
      H.keys("c")
      write_and_send("Rebased on main, ready for another look")
      local body, log = sent(d, "commented on #7")
      H.contains(log, "CALL api --hostname ghe.example.com --method POST repos/acme/widget/issues/7/comments --input -")
      H.eq("Rebased on main, ready for another look", body.body)
      H.not_contains(log, "/reviews", "a PR comment is not a review")
      H.settle()
      assert(pr.conversation, "the conversation comes back after sending")
      -- r on bob's comment starts a reply that quotes it.
      H.keys("gg")
      H.keys("]]")
      H.keys("]]")
      H.keys("r")
      local cm = pr.composer
      assert(cm, "no comment editor")
      local draft = table.concat(api.nvim_buf_get_lines(cm.buf, 0, -1, false), "\n")
      H.contains(draft, "> Looks close.\n> Can we ship it Friday?")
      vim.cmd("stopinsert")
      H.eq(api.nvim_buf_line_count(cm.buf), api.nvim_win_get_cursor(cm.win)[1], "the cursor waits under the quote")
      api.nvim_buf_set_lines(cm.buf, -2, -1, false, { "Yes, Friday works." })
      api.nvim_set_current_win(cm.win)
      for k in pairs(H.notes) do
        H.notes[k] = nil
      end
      H.keys("<C-s>")
      body = sent(d, "commented on #7")
      H.eq("> Looks close.\n> Can we ship it Friday?\n\nYes, Friday works.", body.body)
      reset_gh()
    end,
  },
  {
    "1 leaves the PR for your status; the help lists the review keys",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_pr(d, dir)
      local v = open_pr(dir, d)
      local lines = require("rift.help").lines(require("rift.pr").help_spec())
      H.contains(lines, "Review")
      H.contains(lines, "]t")
      H.contains(lines, "comment on the line (or selection); sent with the review")
      H.contains(lines, "resolve / reopen the thread on this line")
      H.contains(lines, "the PR's conversation: description, comments and reviews")
      api.nvim_set_current_win(v.wins.panel)
      H.keys("1")
      H.eq("status", v.mode)
      H.eq(nil, v.home_adapter)
      reset_gh()
    end,
  },
  {
    "without gh, :RiftPR says what's missing",
    function()
      local dir = H.git_repo()
      require("rift.config").options.pr.gh = "rift-no-such-gh"
      vim.cmd("cd " .. vim.fn.fnameescape(dir))
      vim.cmd("RiftPR 7")
      H.settle()
      H.contains(H.notes, "PR review needs the GitHub CLI (`gh`) on your PATH")
      reset_gh()
    end,
  },
}
