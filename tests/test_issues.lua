-- GitHub issues with a fake `gh`: a shell script that logs every call (and its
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
  *IssueSearch*) cat "$d/list.json" ;;
  *IssueView*) if [ -f "$d/slow" ]; then sleep 2; fi; cat "$d/issue.json" ;;
  *"/issues/"*"/comments"*) echo '{"id": 3}' ;;
  *"--method PATCH"*"/issues/"*) echo '{"number": 12}' ;;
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
  return d
end

local function reset_gh()
  require("rift.issues").close()
  local c = require("rift.pr").composer
  if c then
    pcall(vim.api.nvim_win_close, c.win, true)
    require("rift.pr").composer = nil
  end
  require("rift.pr").drafts = {}
  require("rift.config").options.pr.gh = "gh"
  require("rift.gh").repos = {}
  vim.env.RIFT_GH_DIR = nil
  require("rift.config").options.pr.limit = 50
end

local function calls(d)
  return H.read(d, "log")
end

--- list.json: what the issue search answers, as GitHub's GraphQL search does.
local function write_list(d, issues, total)
  local nodes = {}
  for _, x in ipairs(issues) do
    nodes[#nodes + 1] = vim.tbl_extend("keep", x, {
      state = "OPEN",
      stateReason = vim.NIL,
      body = "",
      author = { login = "nikhil" },
      updatedAt = "2026-11-30T10:00:00Z",
      comments = { totalCount = 0 },
      labels = { nodes = {} },
    })
  end
  H.write(d, "list.json", vim.json.encode({ data = { search = { issueCount = total or #nodes, nodes = nodes } } }))
end

local function comment(db, author, body, at)
  return { id = "IC" .. db, databaseId = db, author = { login = author }, body = body, createdAt = at or "2026-11-30T10:00:00Z" }
end

--- issue.json for issue #12.
local function write_issue(d, opts)
  opts = opts or {}
  local comments = opts.comments
    or { comment(301, "bob", "Same here on 0.12.\nIt flickers on every keypress.", "2026-11-29T10:00:00Z"), comment(302, "nikhil", "Fixed on main, can you check?", "2026-11-30T10:00:00Z") }
  H.write(d, "issue.json", vim.json.encode({
    data = {
      viewer = { login = "nikhil" },
      repository = {
        issue = {
          number = 12,
          title = "Status view flickers",
          url = "https://ghe.example.com/acme/widget/issues/12",
          state = opts.state or "OPEN",
          stateReason = opts.reason or vim.NIL,
          body = "Opening :Rift redraws twice.",
          createdAt = "2026-11-28T09:00:00Z",
          author = { login = "alice" },
          labels = { nodes = { { name = "bug" } } },
          assignees = { nodes = { { login = "nikhil" } } },
          comments = { totalCount = opts.total or #comments, nodes = comments },
        },
      },
    },
  }))
end

local function open_issue(dir, d, n)
  vim.cmd("cd " .. vim.fn.fnameescape(dir))
  vim.cmd("RiftIssues " .. (n or 12))
  H.settle()
  local r = require("rift.issues").reader
  assert(r, "the issue did not open\n" .. table.concat(H.notes, "\n") .. "\n" .. calls(d))
  return r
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

--- Wait for rift's note `note`, then the JSON body of the last gh call that sent one.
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
  local okj, body = pcall(vim.json.decode, H.read(d, "input.json"))
  assert(okj, "gh got no JSON body\ngh log:\n" .. log)
  return body, log
end

local function text(r)
  return table.concat(api.nvim_buf_get_lines(r.buf, 0, -1, false), "\n")
end

return {
  {
    ":RiftIssues 12 reads the issue and its comments, asking the repo's own host",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_issue(d)
      local r = open_issue(dir, d)
      H.eq(r.win, api.nvim_get_current_win())
      local t = text(r)
      H.contains(t, "#12 Status view flickers")
      H.contains(t, "open · bug · assigned to nikhil")
      H.contains(t, "alice opened the issue")
      H.contains(t, "Opening :Rift redraws twice.")
      H.contains(t, "bob commented")
      H.contains(t, "It flickers on every keypress.")
      assert(t:find("bob commented", 1, true) < t:find("nikhil commented", 1, true), "comments out of order")
      -- A thin rule sits over each comment, and only over comments.
      local lines = api.nvim_buf_get_lines(r.buf, 0, -1, false)
      local rules = 0
      for i, l in ipairs(lines) do
        -- "─" is three bytes, so match it as a whole: a line of nothing else.
        if l:find("^ ─") and not l:gsub("─", ""):find("%S") then
          rules = rules + 1
          H.ok(lines[i + 1]:find("commented", 1, true), "a rule is followed by a comment")
        end
      end
      H.eq(2, rules)
      H.contains(calls(d), "--hostname ghe.example.com graphql")
      H.contains(calls(d), "number=12")
      -- ]] and [[ step from entry to entry; q closes.
      H.keys("]]")
      H.contains(api.nvim_get_current_line(), "alice opened the issue")
      H.keys("]]")
      H.contains(api.nvim_get_current_line(), "bob commented")
      H.keys("]]")
      H.contains(api.nvim_get_current_line(), "nikhil commented")
      H.keys("[[")
      H.contains(api.nvim_get_current_line(), "bob commented")
      H.keys("q")
      H.eq(nil, require("rift.issues").reader)
      reset_gh()
    end,
  },
  {
    "a closed issue says how it was closed; older comments past 100 point to GitHub",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_issue(d, { state = "CLOSED", reason = "NOT_PLANNED", total = 105 })
      local r = open_issue(dir, d)
      local t = text(r)
      H.contains(t, "not planned · bug")
      H.contains(t, "⋯ 103 older comments on GitHub (gx)")
      reset_gh()
    end,
  },
  {
    "R fetches the issue again and redraws it",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_issue(d)
      local r = open_issue(dir, d)
      write_issue(d, { comments = { comment(303, "carol", "New one") } })
      H.keys("R")
      H.settle()
      H.contains(text(r), "carol commented")
      H.not_contains(text(r), "bob commented")
      reset_gh()
    end,
  },
  {
    ":RiftIssues with no number lists your open issues; picking one opens it",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_issue(d)
      write_list(d, {
        { number = 12, title = "Status view flickers", labels = { nodes = { { name = "bug" } } }, comments = { totalCount = 2 } },
        { number = 4, title = "Docs typo", state = "CLOSED", stateReason = "COMPLETED" },
      })
      vim.cmd("cd " .. vim.fn.fnameescape(dir))
      local real, seen, title = vim.ui.select, {}, nil
      vim.ui.select = function(items, opts, cb)
        title = opts.prompt
        for _, it in ipairs(items) do
          seen[#seen + 1] = it.text
        end
        for _, it in ipairs(items) do
          if it.text:find("#12", 1, true) then
            return cb(it)
          end
        end
        cb(nil)
      end
      local ok, err = pcall(function()
        vim.cmd("RiftIssues")
        H.settle()
        H.settle()
      end)
      vim.ui.select = real
      assert(ok, err)
      H.contains(title, "Issues · acme/widget   [Mine open]  Mine closed  Assigned to me  All open  All closed")
      H.eq(7, #seen) -- 2 issues, search, then the 4 other views
      H.contains(seen[1], "bug")
      H.contains(seen[1], "2 comments")
      H.contains(seen[2], "closed")
      H.not_contains(seen[1], "nikhil") -- your own view leaves your name out
      H.contains(seen[3], "⌕ Search all issues…")
      H.contains(seen[4], "→ Mine closed")
      -- GitHub filters and sorts: one search, issues only.
      H.contains(calls(d), "q=repo:acme/widget is:issue is:open author:@me sort:updated-desc")
      H.contains(calls(d), "first=50")
      assert(require("rift.issues").reader, "picking opened the issue")
      reset_gh()
    end,
  },
  {
    ":RiftIssues assigned opens the list on issues assigned to you",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_list(d, {}, 0)
      local captured
      _G.Snacks = { picker = { pick = function(opts)
        captured = opts
      end } }
      local ok, err = pcall(function()
        vim.cmd("cd " .. vim.fn.fnameescape(dir))
        vim.cmd("RiftIssues assigned")
        H.settle()
        H.contains(captured.title, "[Assigned to me]")
        H.contains(calls(d), "is:open assignee:@me sort:updated-desc")
        H.eq({ "assigned", "all", "all-closed" }, vim.fn.getcompletion("RiftIssues a", "cmdline"))
      end)
      _G.Snacks = nil
      reset_gh()
      assert(ok, err)
    end,
  },
  {
    "in snacks, Tab switches the issue views and C-s searches GitHub",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_issue(d)
      write_list(d, {}, 0)
      local captured
      _G.Snacks = { picker = { pick = function(opts)
        captured = opts
      end } }
      local ok, err = pcall(function()
        vim.cmd("cd " .. vim.fn.fnameescape(dir))
        vim.cmd("RiftIssues")
        H.settle()
        H.contains(captured.items[1].text, "You have no open issues here")
        local function press(lhs, typed)
          local name = captured.win.input.keys[lhs][1]
          captured.actions[name].action(H.fake_picker(captured, typed))
          vim.wait(50)
          H.settle()
        end
        write_list(d, {
          { number = 9, title = "Crash on start", author = { login = "bob" }, state = "CLOSED", stateReason = "NOT_PLANNED" },
        }, 30)
        press("<S-Tab>")
        H.contains(captured.title, "[All closed]")
        H.contains(calls(d), "q=repo:acme/widget is:issue is:closed sort:updated-desc")
        H.contains(captured.items[1].text, "not planned")
        H.contains(captured.items[1].text, "bob") -- anyone's issues, so authors show
        H.contains(captured.items[2].text, "29 more")
        press("<Tab>")
        H.contains(captured.title, "[Mine open]")
        press("<C-s>", "  label:bug crash ")
        H.contains(calls(d), "q=repo:acme/widget is:issue label:bug crash sort:updated-desc")
        H.contains(captured.title, "Issues · acme/widget   Search: label:bug crash")
        press("<C-s>", "#12")
        assert(require("rift.issues").reader, "an issue number opens that issue")
      end)
      _G.Snacks = nil
      reset_gh()
      assert(ok, err)
    end,
  },
  {
    "c comments on the issue; it shows once GitHub has it and the window comes back",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_issue(d)
      open_issue(dir, d)
      local issues = require("rift.issues")
      H.keys("c")
      H.eq(nil, issues.reader, "the issue window steps aside while you write")
      write_issue(d, { comments = { comment(301, "bob", "Same here on 0.12."), comment(304, "nikhil", "Still flickers for me after the fix") } })
      write_and_send("Still flickers for me after the fix")
      local body, log = sent(d, "commented on #12")
      H.contains(log, "CALL api --hostname ghe.example.com --method POST repos/acme/widget/issues/12/comments --input -")
      H.eq("Still flickers for me after the fix", body.body)
      H.settle()
      local r = issues.reader
      assert(r, "the issue window comes back after sending")
      H.contains(text(r), "Still flickers for me after the fix")
      H.contains(api.nvim_get_current_line(), "nikhil commented", "the cursor lands on the newest comment")
      reset_gh()
    end,
  },
  {
    "r quotes the comment under the cursor; q keeps the draft for next time",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_issue(d)
      open_issue(dir, d)
      local issues, pr = require("rift.issues"), require("rift.pr")
      H.keys("]]")
      H.keys("]]")
      H.keys("r")
      local cm = pr.composer
      assert(cm, "no comment editor")
      local draft = table.concat(api.nvim_buf_get_lines(cm.buf, 0, -1, false), "\n")
      H.contains(draft, "> Same here on 0.12.\n> It flickers on every keypress.")
      vim.cmd("stopinsert")
      api.nvim_buf_set_lines(cm.buf, -2, -1, false, { "Which terminal?" })
      api.nvim_set_current_win(cm.win)
      H.keys("q")
      H.settle()
      assert(issues.reader, "the issue window comes back after cancelling")
      H.contains(api.nvim_get_current_line(), "bob commented", "back on the comment you were on")
      H.keys("r")
      H.contains(table.concat(api.nvim_buf_get_lines(pr.composer.buf, 0, -1, false), "\n"), "Which terminal?")
      write_and_send("> Same here on 0.12.\n\nWhich terminal?")
      local body = sent(d, "commented on #12")
      H.eq("> Same here on 0.12.\n\nWhich terminal?", body.body)
      reset_gh()
    end,
  },
  {
    "x closes the issue as completed or not planned, after asking which; on a closed one it reopens",
    function()
      local dir, d = H.git_repo(), gh_dir()
      write_issue(d)
      local r = open_issue(dir, d)
      local real, offered, wants = vim.ui.select, {}, { "not planned", false, "Reopen" }
      vim.ui.select = function(items, _, cb)
        local labels = {}
        for _, it in ipairs(items) do
          labels[#labels + 1] = it.label
        end
        offered[#offered + 1] = labels
        local want = table.remove(wants, 1)
        for _, it in ipairs(items) do
          if want and it.label:find(want, 1, true) then
            return cb(it)
          end
        end
        cb(nil)
      end
      local ok, err = pcall(function()
        write_issue(d, { state = "CLOSED", reason = "NOT_PLANNED" })
        H.keys("x")
        local body, log = sent(d, "closed #12 as not planned")
        H.eq({ "Close #12 as completed", "Close #12 as not planned" }, offered[1])
        H.contains(log, "CALL api --hostname ghe.example.com --method PATCH repos/acme/widget/issues/12 --input -")
        H.eq({ state = "closed", state_reason = "not_planned" }, body)
        H.settle()
        H.contains(text(r), "not planned · bug")
        -- Esc in the menu changes nothing.
        local before = calls(d)
        H.keys("x")
        H.settle()
        H.eq(before, calls(d))
        -- Closed: x offers only reopening.
        write_issue(d)
        H.keys("x")
        body = sent(d, "reopened #12")
        H.eq({ "Reopen #12" }, offered[3])
        H.eq({ state = "open" }, body)
        H.settle()
        H.contains(text(r), "open · bug")
      end)
      vim.ui.select = real
      reset_gh()
      assert(ok, err)
    end,
  },
  {
    "? lists the issue keys",
    function()
      local lines = require("rift.help").lines(require("rift.issues").help_spec())
      H.contains(lines, "Issue")
      H.contains(lines, "open the issue on GitHub")
      H.contains(lines, "reply, quoting the comment under the cursor")
      H.contains(lines, "close the issue (completed or not planned), or reopen it")
      H.contains(lines, "fetch the issue again")
    end,
  },
  {
    "an issue GitHub doesn't have says so",
    function()
      local dir, d = H.git_repo(), gh_dir()
      H.write(d, "issue.json", vim.json.encode({ data = { viewer = { login = "nikhil" }, repository = { issue = vim.NIL } } }))
      vim.cmd("cd " .. vim.fn.fnameescape(dir))
      vim.cmd("RiftIssues 40")
      H.settle()
      H.contains(H.notes, "no issue #40 in acme/widget")
      H.eq(nil, require("rift.issues").reader)
      reset_gh()
    end,
  },
}
