local H = require("tests.helpers")
local api = vim.api

local function git(dir, cmd)
  return H.sh(dir, "git " .. cmd)
end

local function jj(dir, cmd)
  return H.sh(dir, "jj --no-pager --color=never " .. cmd .. " 2>/dev/null")
end

--- Open the push / fetch menu with `key`, then press `choice` in it.
local function menu(key, choice)
  H.keys(key)
  local m = require("rift.screen").current_menu
  assert(m and api.nvim_win_is_valid(m.win), "the menu did not open")
  local lines = vim.deepcopy(m.lines)
  if choice then
    H.keys(choice)
    H.settle()
  end
  return lines
end

local function entries(dir)
  return require("rift.output").list(dir)
end

--- Highlight groups drawn on the screen line under the cursor.
local function cursor_hls(s)
  local row = api.nvim_win_get_cursor(s.win)[1] - 1
  local out = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(s.buf, require("rift.panel").ns, { row, 0 }, { row, -1 }, { details = true })) do
    if m[4].hl_group then
      out[#out + 1] = m[4].hl_group
    end
  end
  return out
end

--- Add `n` remote branches origin/user/topic-1 … topic-n (and origin/zeta-special)
--- straight into the ref store, like a monorepo remote nobody checked out.
local function many_remote(dir, n)
  local base = git(dir, "rev-parse main")
  local lines = {}
  for i = 1, n do
    lines[#lines + 1] = ("create refs/remotes/origin/user/topic-%d %s"):format(i, base)
  end
  lines[#lines + 1] = "create refs/remotes/origin/zeta-special " .. base
  local f = assert(io.open(dir .. "/.refs-in", "w"))
  f:write(table.concat(lines, "\n") .. "\n")
  f:close()
  git(dir, "update-ref --stdin < .refs-in && rm .refs-in && git pack-refs --all")
end

--- Record every command the adapter runs.
local function record(s)
  local calls = {}
  local real = s.adapter.run
  s.adapter.run = function(self, args, ...)
    calls[#calls + 1] = table.concat(args, " ")
    return real(self, args, ...)
  end
  return calls
end

--- The names of the rows in the Local / Bookmarks section, top to bottom.
local function local_rows(s)
  local out = {}
  for _, l in ipairs(H.screen_lines(s)) do
    local name = l:match("^%S*%s*⎇ (%S+)")
    if name then
      out[#out + 1] = name
    end
  end
  return out
end

local function search(s, q)
  vim.api.nvim_set_current_win(s.win)
  H.input(q, function()
    H.keys("/")
  end)
  return H.screen_lines(s)
end

local cases = {
  {
    "git: lists local and remote branches with tracking and ahead counts",
    function()
      local dir = H.git_repo()
      local s = H.screen(dir)
      local lines = H.screen_lines(s)
      H.contains(require("rift.headerbar").text(), " 1 status   2 graph   3 branches   4 stash ")
      H.contains(lines, "Local 2")
      H.contains(lines, "⎇ feature  → origin/feature ↑2")
      H.contains(lines, "⎇ main  no upstream")
      H.contains(lines, "Remote origin 2")
      H.contains(lines, "⇡ origin/feature  ← feature")
      H.contains(lines, "⇡ origin/main")
      -- The cursor starts on the checked-out branch and the pane shows its commits.
      H.eq("feature", s:item_at().ref.name)
      local side = H.side_lines(s)
      H.contains(side, "f3")
      -- The reads that loaded the list fold into one line under the commits.
      H.contains(side, " commands · git ")
    end,
  },
  {
    "git: the branches list numbers its lines like a code buffer; the stash list doesn't",
    function()
      local dir = H.git_repo()
      local s = H.screen(dir)
      H.eq(true, vim.wo[s.win].number)
      H.eq(true, vim.wo[s.win].relativenumber)
      H.eq(require("rift.win").text_width(s.win), s.text_w)
      -- The output and commit panes stay bare.
      H.eq(false, vim.wo[s.owin].number)
      local sh = H.screen(dir, "shelf")
      H.eq(false, vim.wo[sh.win].number)
      H.eq(false, vim.wo[sh.win].relativenumber)
    end,
  },
  {
    "git: local branches list the checked-out one first, then newest commit first",
    function()
      local dir = H.git_repo()
      -- Names in the opposite order to their commit times.
      for name, date in pairs({ ["aaa-old"] = "2020-01-01T00:00:00Z", ["mmm-mid"] = "2022-01-01T00:00:00Z", ["zzz-new"] = "2024-01-01T00:00:00Z" }) do
        git(dir, ("branch %s $(GIT_COMMITTER_DATE=%s git commit-tree main^{tree} -p main -m %s)"):format(name, date, name))
      end
      local s = H.screen(dir)
      -- feature is checked out; main's commit is from now.
      H.eq({ "feature", "main", "zzz-new", "mmm-mid", "aaa-old" }, local_rows(s))
    end,
  },
  {
    "git: <CR> switches branch, n makes one, R renames, D deletes",
    function()
      local dir = H.git_repo()
      local s = H.screen(dir)
      H.screen_goto(s, "⎇ main")
      H.keys("<CR>")
      H.eq("main", git(dir, "branch --show-current"))
      -- Uncommitted changes came along.
      H.contains(git(dir, "status --porcelain"), "src/util.lua")
      H.screen_goto(s, "⎇ feature")
      H.input("topic", function()
        H.keys("n")
      end)
      H.eq("topic", git(dir, "branch --show-current"))
      H.eq(git(dir, "rev-parse feature"), git(dir, "rev-parse topic"))
      H.screen_goto(s, "⎇ topic")
      H.input("topic-2", function()
        H.keys("R")
      end)
      H.eq("topic-2", git(dir, "branch --show-current"))
      H.contains(H.screen_lines(s), "⎇ topic-2")
      -- The checked-out branch can't be deleted.
      H.screen_goto(s, "⎇ topic-2")
      H.keys("D")
      H.contains(H.notes, "topic-2 is checked out")
      H.screen_goto(s, "⎇ main")
      local asked = H.answer(true, function()
        H.keys("D")
      end)
      H.contains(asked[1], "Delete branch main?")
      H.eq("", git(dir, "branch --list main"))
    end,
  },
  {
    "git: D asks again before deleting an unmerged branch",
    function()
      local dir = H.git_repo()
      git(dir, "branch spike main && git checkout -q spike && git commit -q --allow-empty -m spike && git checkout -q feature")
      local s = H.screen(dir)
      H.screen_goto(s, "⎇ spike")
      local asked = H.answer(true, function()
        H.keys("D")
      end)
      H.eq(2, #asked)
      H.contains(asked[2], "aren't merged anywhere")
      H.eq("", git(dir, "branch --list spike"))
    end,
  },
  {
    "git: <CR> on a remote branch makes a tracking local branch",
    function()
      local dir = H.git_repo()
      git(dir, "branch -q -D main && git update-ref refs/remotes/origin/release HEAD~1")
      local s = H.screen(dir)
      -- Not one of yours, so it shows once all remote branches do.
      H.not_contains(H.screen_lines(s), "origin/release")
      H.screen_goto(s, "Show all remote")
      H.keys("<CR>")
      H.screen_goto(s, "⇡ origin/release")
      H.keys("<CR>")
      H.eq("release", git(dir, "branch --show-current"))
      H.eq("origin/release", git(dir, "rev-parse --abbrev-ref release@{upstream}"))
    end,
  },
  {
    "git: t sets and unsets the upstream",
    function()
      local dir = H.git_repo()
      local s = H.screen(dir)
      H.screen_goto(s, "⇡ origin/main")
      H.keys("t")
      H.eq("origin/main", git(dir, "rev-parse --abbrev-ref main@{upstream}"))
      H.contains(H.screen_lines(s), "⎇ main  → origin/main")
      H.screen_goto(s, "⎇ main")
      H.keys("t")
      H.contains(H.screen_lines(s), "⎇ main  no upstream")
    end,
  },
  {
    "git: P pushes to the upstream and the result lands in the output pane",
    function()
      local dir = H.git_repo()
      local bare = H.bare_remote(dir)
      H.sh(dir, "git push -q origin main && git push -q origin feature~2:refs/heads/feature && git fetch -q origin")
      local s = H.screen(dir)
      H.screen_goto(s, "⎇ feature")
      local lines = menu("P")
      H.contains(lines, "Push feature")
      H.contains(lines, "p    push to origin/feature  · 2 commits")
      H.contains(lines, "f    force with lease")
      H.contains(lines, "F    fetch trunk and the branches you track")
      H.contains(lines, "r    pull, rebasing feature")
      H.keys("p")
      H.settle()
      H.eq(git(dir, "rev-parse feature"), H.sh(bare, "git rev-parse feature"))
      local e = entries(dir)[1]
      H.ok(e and e.ok, "the push succeeded")
      H.eq("push origin feature", e.label)
      H.contains(H.side_lines(s), "✓ push origin feature · updated")
      H.contains(H.screen_lines(s), "⎇ feature  → origin/feature")
      H.not_contains(H.screen_lines(s), "↑2")
    end,
  },
  {
    "git: a rejected push says why; force with lease asks first",
    function()
      local dir = H.git_repo()
      local bare = H.bare_remote(dir)
      H.sh(dir, "git push -q origin feature && git fetch -q origin")
      -- Someone else rewrites the remote branch.
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q feature && git commit -q --allow-empty -m theirs && git push -q origin feature")
      git(dir, "commit -q --allow-empty -m mine")
      local s = H.screen(dir)
      H.screen_goto(s, "⎇ feature")
      menu("P", "p")
      local e = entries(dir)[1]
      H.ok(e and not e.ok, "the push was rejected")
      H.contains(e.note, "rejected")
      H.contains(H.side_lines(s), "✗ push origin feature · rejected")
      -- The lease is the last fetch, so a fetch first lets force overwrite it.
      git(dir, "fetch -q origin")
      local asked = H.answer(true, function()
        menu("P", "f")
      end)
      H.contains(asked[1], "Force-push feature to origin/feature?")
      H.eq(git(dir, "rev-parse feature"), H.sh(bare, "git rev-parse feature"))
    end,
  },
  {
    "git: a branch with no upstream is pushed and tracked",
    function()
      local dir = H.git_repo()
      local bare = H.bare_remote(dir)
      local s = H.screen(dir)
      H.screen_goto(s, "⎇ main")
      local lines = menu("P", "p")
      H.contains(lines, "push to origin/main and track it")
      H.eq(git(dir, "rev-parse main"), H.sh(bare, "git rev-parse main"))
      H.eq("origin/main", git(dir, "rev-parse --abbrev-ref main@{upstream}"))
    end,
  },
  {
    "git: F fetches and m fast-forwards the branch",
    function()
      local dir = H.git_repo()
      local bare = H.bare_remote(dir)
      H.sh(dir, "git push -q origin feature && git fetch -q origin")
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q feature && git commit -q --allow-empty -m upstream-work && git push -q origin feature")
      local s = H.screen(dir)
      menu("F", "F")
      H.ok(entries(dir)[1].ok, "fetch ran")
      H.contains(H.screen_lines(s), "↓1")
      git(dir, "stash -q -u")
      menu("F", "m")
      local e = entries(dir)[2]
      H.ok(e.ok, "pull ran: " .. tostring(e.note))
      H.eq("upstream-work", git(dir, "log -1 --format=%s"))
    end,
  },
  {
    "git: F fetches trunk and tracked branches only, pruning one deleted on the remote; a fetches everything",
    function()
      local dir = H.git_repo()
      local bare = H.bare_remote(dir)
      H.sh(dir, "git push -q origin main feature main:refs/heads/other main:refs/heads/gone && git fetch -q origin")
      git(dir, "branch -q --track gone origin/gone")
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q feature && git commit -q --allow-empty -m on-feature && git push -q origin feature"
        .. " && git checkout -q main && git commit -q --allow-empty -m on-main && git push -q origin main main:other && git push -q origin --delete gone")
      local before_other = git(dir, "rev-parse origin/other")
      local s = H.screen(dir)
      local lines = menu("F")
      H.contains(lines, "F    fetch trunk and the branches you track")
      H.contains(lines, "a    fetch everything from every remote  · slow on a big remote")
      H.keys("F")
      H.settle()
      -- feature (tracked) and main (trunk) moved; other didn't; gone is pruned.
      H.eq(H.sh(bare, "git rev-parse feature"), git(dir, "rev-parse origin/feature"))
      H.eq(H.sh(bare, "git rev-parse main"), git(dir, "rev-parse origin/main"))
      H.eq(before_other, git(dir, "rev-parse origin/other"))
      H.eq("", git(dir, "for-each-ref refs/remotes/origin/gone"))
      local e = entries(dir)[#entries(dir)]
      H.ok(e.ok, "the fetch ran: " .. tostring(e.note))
      H.eq("fetch origin: 3 branches", e.label)
      H.eq("3 refs updated", e.note)
      H.contains(H.screen_lines(s), "⎇ gone  → origin/gone gone")
      -- a fetches the rest.
      menu("F", "a")
      H.eq(H.sh(bare, "git rev-parse other"), git(dir, "rev-parse origin/other"))
      H.eq("fetch --all", entries(dir)[#entries(dir)].label)
    end,
  },
  {
    "git: F then n lists remote branch names without fetching commits and drops deleted ones",
    function()
      local dir = H.git_repo()
      local bare = H.bare_remote(dir)
      H.sh(dir, "git push -q origin main feature main:refs/heads/a main:refs/heads/b && git fetch -q origin")
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q -b c && git commit -q --allow-empty -m on-c && git push -q origin c && git push -q origin --delete b")
      local c = H.sh(bare, "git rev-parse c")
      H.screen(dir)
      local lines = menu("F")
      H.contains(lines, "n    refresh remote branch names  · no commits; drops deleted ones")
      H.keys("n")
      H.settle()
      local e = entries(dir)[#entries(dir)]
      H.ok(e.ok, "ls-remote ran: " .. tostring(e.note))
      H.eq("list branch names on origin", e.label)
      H.eq("4 branches · 1 not fetched · 1 gone", e.note)
      H.eq("", git(dir, "for-each-ref refs/remotes/origin/b refs/remotes/origin/c"))
      H.ok(vim.system({ "git", "-C", dir, "cat-file", "-e", c }):wait().code ~= 0, "c's commit was downloaded")
      local saved = require("rift.names").read(require("rift.vcs").detect(dir), { "origin" }).origin
      H.ok(saved, "the names were saved")
      H.eq(4, #saved.names)
      H.contains(vim.tbl_map(function(x)
        return x[1] .. " " .. x[2]
      end, saved.names), "c " .. c)
      -- Fetching everything makes the list stale, so it goes.
      menu("F", "a")
      H.eq(nil, require("rift.names").read(require("rift.vcs").detect(dir), { "origin" }).origin)
    end,
  },
  {
    "git: Show all remote lists names the last refresh saw, lighter until fetched; f fetches one",
    function()
      local dir = H.git_repo()
      local bare = H.bare_remote(dir)
      H.sh(dir, "git push -q origin main feature && git fetch -q origin")
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q -b newone && git commit -q --allow-empty -m on-newone && git push -q origin newone")
      local s = H.screen(dir)
      menu("F", "n")
      H.screen_goto(s, "Show all remote")
      H.keys("<CR>")
      H.contains(H.screen_lines(s), "Remote origin 3")
      H.screen_goto(s, "⇡ origin/newone")
      local r = s:item_at().ref
      H.ok(r.unfetched, "newone is listed as not fetched")
      H.contains(cursor_hls(s), "RiftUnfetched")
      H.contains(H.side_lines(s), "not fetched yet · f fetches it")
      -- Nothing to check out or diff until it's fetched.
      H.keys("<CR>")
      H.contains(H.notes, "origin/newone isn't fetched yet: f fetches it")
      H.keys("f")
      H.settle()
      H.screen_goto(s, "⇡ origin/newone")
      H.ok(not s:item_at().ref.unfetched, "newone is fetched now")
      H.not_contains(cursor_hls(s), "RiftUnfetched")
      H.contains(cursor_hls(s), "RiftRev")
      H.screen_goto(s, "⇡ origin/feature")
      H.contains(cursor_hls(s), "RiftRev")
    end,
  },
  {
    "git: a fetched remote branch gets ↓ when the last names refresh saw it at a commit you don't have",
    function()
      local dir = H.git_repo()
      local bare = H.bare_remote(dir)
      H.sh(dir, "git push -q origin main feature && git fetch -q origin")
      local s = H.screen(dir)
      menu("F", "n")
      H.contains(H.screen_lines(s), "⇡ origin/feature  ← feature")
      H.not_contains(H.screen_lines(s), "↓\n")
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q feature && git commit -q --allow-empty -m theirs && git push -q origin feature")
      menu("F", "n")
      H.contains(H.screen_lines(s), "⇡ origin/feature  ← feature ↓")
      H.screen_goto(s, "⇡ origin/feature")
      H.contains(H.side_lines(s), "↓ origin has newer commits · f fetches them")
      H.not_contains(H.screen_lines(s), "⇡ origin/main  trunk ↓")
      -- Fetching it clears the mark, even when the remote moved again since the refresh.
      H.sh(other, "cd c && git commit -q --allow-empty -m again && git push -q origin feature")
      menu("F", "F")
      H.eq(H.sh(bare, "git rev-parse feature"), git(dir, "rev-parse origin/feature"))
      H.not_contains(H.screen_lines(s), "← feature ↓")
    end,
  },
  {
    "git: F with nothing tracked and no remote trunk yet says so, or drops the trunk that's missing",
    function()
      local dir = H.git_repo()
      local bare = H.bare_remote(dir)
      H.sh(dir, "git push -q origin main")
      -- Forget origin/HEAD and every remote-tracking ref, as in a fresh clone that never fetched.
      H.sh(dir, "git symbolic-ref -d refs/remotes/origin/HEAD; git for-each-ref --format='delete %(refname)' refs/remotes | git update-ref --stdin && git branch -q --unset-upstream feature")
      H.screen(dir)
      menu("F", "F")
      local e = entries(dir)[#entries(dir)]
      H.ok(e.ok, "the fetch ran: " .. tostring(e.note))
      H.eq(H.sh(bare, "git rev-parse main"), git(dir, "rev-parse origin/main"))
      H.eq("", git(dir, "for-each-ref refs/remotes/origin/master"))
      git(dir, "remote remove origin")
      menu("F", "F")
      H.contains(H.notes, "no remote to fetch from")
    end,
  },
  {
    "git: f fetches just the branch under the cursor; on a local one, its upstream",
    function()
      local dir = H.git_repo()
      local bare = H.bare_remote(dir)
      H.sh(dir, "git push -q origin main feature main:refs/heads/other && git fetch -q origin")
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q feature && git commit -q --allow-empty -m on-feature && git push -q origin feature"
        .. " && git checkout -q main && git commit -q --allow-empty -m on-main && git push -q origin main main:other")
      local before_other = git(dir, "rev-parse origin/other")
      local s = H.screen(dir)
      -- A local row fetches the branch it tracks, and nothing else.
      H.screen_goto(s, "⎇ feature")
      H.keys("f")
      H.settle()
      H.eq(H.sh(bare, "git rev-parse feature"), git(dir, "rev-parse origin/feature"))
      H.eq(before_other, git(dir, "rev-parse origin/other"))
      H.ok(git(dir, "rev-parse origin/main") ~= H.sh(bare, "git rev-parse main"), "main was fetched too")
      local e = entries(dir)[#entries(dir)]
      H.ok(e and e.ok, "the fetch ran")
      H.eq("fetch origin/feature", e.label)
      H.contains(H.side_lines(s), "✓ fetch origin/feature · 1 ref updated")
      H.contains(H.screen_lines(s), "↓1")
      -- A remote row fetches itself.
      H.screen_goto(s, "⇡ origin/main")
      H.keys("f")
      H.settle()
      H.eq(H.sh(bare, "git rev-parse main"), git(dir, "rev-parse origin/main"))
      H.eq(before_other, git(dir, "rev-parse origin/other"))
      H.eq("fetch origin/main", entries(dir)[#entries(dir)].label)
      -- A local branch with no upstream says so.
      H.screen_goto(s, "⎇ main")
      local n = #entries(dir)
      H.keys("f")
      H.settle()
      H.eq(n, #entries(dir), "nothing was fetched")
      H.contains(H.notes, "main has no upstream: t picks one")
    end,
  },
  {
    "git: d diffs the working tree against a branch",
    function()
      local dir = H.git_repo()
      local s = H.screen(dir)
      H.screen_goto(s, "⇡ origin/main")
      H.keys("d")
      local v = H.view()
      H.ok(v and v.mode == "files", "a compare view opened")
      H.contains(H.paths(v), "src/new.lua")
    end,
  },
  {
    "3 / 1 move between the status view and branches, reusing tabs",
    function()
      local dir = H.git_repo()
      local v = H.status(dir)
      local tab = api.nvim_get_current_tabpage()
      api.nvim_set_current_win(v.wins.panel)
      H.keys("3")
      local s = require("rift.screen").get()
      H.ok(s and s.kind == "branches", "branches opened")
      local n = #api.nvim_list_tabpages()
      H.keys("1")
      H.eq(tab, api.nvim_get_current_tabpage())
      api.nvim_set_current_win(v.wins.panel)
      H.keys("3")
      H.eq(s.tab, api.nvim_get_current_tabpage())
      H.eq(n, #api.nvim_list_tabpages())
    end,
  },
  {
    "git: many remote branches: only yours load, Show all remote adds the rest by name, / searches them",
    function()
      local dir = H.git_repo()
      many_remote(dir, 3000)
      local s = H.screen(dir)
      local lines = H.screen_lines(s)
      H.contains(lines, "Remote origin 2")
      H.contains(lines, "⇡ origin/main  trunk")
      H.contains(lines, "⇡ origin/feature  ← feature")
      H.contains(lines, "Show all remote")
      H.not_contains(lines, "topic-")
      -- No command reads the commits of every remote branch.
      local calls = record(s)
      s:refresh()
      H.settle()
      for _, c in ipairs(calls) do
        H.ok(not (c:find("subject", 1, true) and c:find("refs/remotes$")), "read every remote commit: " .. c)
      end
      -- Before expanding, / only searches what's shown.
      lines = search(s, "zeta")
      H.contains(lines, "/ zeta")
      H.contains(lines, "Nothing you have matches")
      H.contains(lines, "Show all remote")
      -- Expand: every remote branch by name, a page at a time.
      H.screen_goto(s, "Show all remote")
      H.keys("<CR>")
      lines = H.screen_lines(s)
      H.contains(lines, "⇡ origin/zeta-special")
      H.not_contains(lines, "Show all remote")
      -- Drawn rows get their date and subject, one page per command.
      H.screen_goto(s, "⇡ origin/zeta-special")
      H.eq("main-2", s:item_at().ref.subject)
      H.ok(s:item_at().ref.date, "a drawn row has its date")
      local paged = 0
      for _, c in ipairs(calls) do
        if c:find("*subject", 1, true) then
          paged = paged + 1
          local _, n = c:gsub("refs/remotes/", "")
          H.ok(n <= 100, "dated more than a page: " .. n)
        end
      end
      H.eq(1, paged)
      H.not_contains(lines, "topic-")
      for _, c in ipairs(calls) do
        H.ok(not (c:find("subject", 1, true) and c:find("refs/remotes$")), "read every remote commit: " .. c)
      end
      -- The search now covers every remote branch.
      H.keys("<Esc>")
      lines = H.screen_lines(s)
      H.contains(lines, "Remote origin 3003")
      H.contains(lines, "Show more")
      H.ok(#lines < 150, "rendered a page, not every branch: " .. #lines)
      lines = search(s, "topic-2999")
      H.contains(lines, "⇡ origin/user/topic-2999")
      H.contains(lines, "Remote origin 1")
      H.not_contains(lines, "topic-2998")
      H.not_contains(lines, "⎇ feature")
      -- Words narrow it down in any order.
      lines = search(s, "299 user")
      H.contains(lines, "Remote origin 13")
      -- The pane shows a names-only branch's commits.
      lines = search(s, "topic-2999")
      H.screen_goto(s, "⇡ origin/user/topic-2999")
      H.contains(H.side_lines(s), "main-2")
      H.keys("<Esc>")
      H.not_contains(H.screen_lines(s), "/ topic")
      -- Show more adds the next page under the cursor.
      local before = #H.screen_lines(s)
      H.screen_goto(s, "Show more")
      H.keys("<CR>")
      lines = H.screen_lines(s)
      H.ok(#lines > before + 400, "Show more added a page")
      H.eq("remote", s:item_at().ref.kind)
      H.eq("main-2", s.line_map[#lines - 1].ref.subject)
      -- Rows past the drawn pages stay names only.
      local dated = 0
      for _, r in ipairs(s.data.all.origin) do
        dated = dated + (r.dated and 1 or 0)
      end
      H.ok(dated <= 700, "dated rows that were never drawn: " .. dated)
      -- W goes back to just yours.
      H.keys("W")
      lines = H.screen_lines(s)
      H.contains(lines, "Remote origin 2")
      H.contains(lines, "Show all remote")
      H.not_contains(lines, "zeta")
    end,
  },
  {
    "git: t on a branch with no upstream offers every remote branch, same name first",
    function()
      local dir = H.git_repo()
      many_remote(dir, 50)
      git(dir, "update-ref refs/remotes/origin/spike main && git branch spike main")
      local s = H.screen(dir)
      H.screen_goto(s, "⎇ spike")
      local picker = require("rift.picker")
      local real = picker.select
      local seen
      picker.select = function(items, _, cb)
        seen = items
        cb(items[1])
      end
      local ok, err = pcall(H.keys, "t")
      picker.select = real
      assert(ok, err)
      H.ok(seen and #seen >= 53, "offered every remote branch")
      H.eq("origin/spike", seen[1].ref.name)
      H.eq("origin/spike", git(dir, "rev-parse --abbrev-ref spike@{upstream}"))
    end,
  },
  {
    "jj: lists bookmarks, tracks, pushes and fetches",
    function()
      local dir = H.jj_repo()
      local bare = H.bare_remote(dir, true)
      local s = H.screen(dir)
      local lines = H.screen_lines(s)
      H.contains(require("rift.headerbar").text(), "3 bookmarks   4 op log")
      H.contains(lines, "Bookmarks 2")
      H.contains(lines, "⎇ feature  local ")
      H.eq("feature", s:item_at().ref.name)
      local m = menu("P")
      H.contains(m, "p    push feature to origin  · new on origin")
      H.contains(m, "t    push every tracked bookmark that moved")
      H.keys("p")
      H.settle()
      H.eq(jj(dir, "log --no-graph -r feature -T commit_id"), H.sh(bare, "git rev-parse feature"))
      -- One row per bookmark: its sync with origin says it all (no tracked section).
      H.contains(H.screen_lines(s), "⎇ feature  ✓ ")
      H.not_contains(H.screen_lines(s), "Tracked on")
      H.not_contains(H.screen_lines(s), "⇡ feature ")
      H.contains(H.side_lines(s), "✓ push feature to origin")
      -- t on the bookmark stops tracking its remote copy, and t again tracks it.
      H.screen_goto(s, "⎇ feature")
      H.keys("t")
      H.contains(H.screen_lines(s), "⎇ feature  untracked")
      H.keys("t")
      H.contains(H.screen_lines(s), "⎇ feature  ✓ ")
      menu("F", "F")
      H.ok(entries(dir)[#entries(dir)].ok, "fetch ran")
    end,
  },
  {
    "jj: bookmarks list the one at @ first, then newest commit first, in one jj bookmark call",
    function()
      local dir = H.jj_repo()
      for name, date in pairs({ ["aaa-old"] = "2020-01-01T00:00:00Z", ["mmm-mid"] = "2022-01-01T00:00:00Z", ["zzz-new"] = "2024-01-01T00:00:00Z" }) do
        H.sh(dir, ("JJ_TIMESTAMP=%s jj new main --no-edit -m %s 2>/dev/null"):format(date, name))
        jj(dir, ("bookmark create %s -r 'description(glob:\"%s*\")'"):format(name, name))
      end
      local s = H.screen(dir)
      -- feature is where @ is; main's commit is from now.
      H.eq({ "feature", "main", "zzz-new", "mmm-mid", "aaa-old" }, local_rows(s))
      -- Sorting reads no more than the one bookmark list.
      local calls = record(s)
      s:refresh()
      H.settle()
      local lists = 0
      for _, c in ipairs(calls) do
        if c:match("^bookmark list") then
          lists = lists + 1
        end
      end
      H.eq(1, lists)
      H.eq({ "feature", "main", "zzz-new", "mmm-mid", "aaa-old" }, local_rows(s))
    end,
  },
  {
    "jj: F fetches trunk and tracked bookmarks only; a fetches everything",
    function()
      local dir = H.jj_repo()
      local bare = H.bare_remote(dir, true)
      H.sh(dir, "git push -q origin main feature main:refs/heads/other main:refs/heads/gone")
      jj(dir, "git fetch")
      jj(dir, "bookmark track feature@origin gone@origin")
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q feature && git commit -q --allow-empty -m on-feature && git push -q origin feature"
        .. " && git checkout -q main && git commit -q --allow-empty -m on-main && git push -q origin main main:other && git push -q origin --delete gone")
      local function at(name)
        return jj(dir, ("log --no-graph -r 'remote_bookmarks(exact:%q, exact:\"origin\")' -T commit_id"):format(name))
      end
      local before_other = at("other")
      H.screen(dir)
      local lines = menu("F")
      H.contains(lines, "F    fetch trunk and the bookmarks you track")
      H.contains(lines, "a    fetch everything from every remote")
      H.keys("F")
      H.settle()
      H.eq(H.sh(bare, "git rev-parse feature"), at("feature"))
      H.eq(H.sh(bare, "git rev-parse main"), at("main"))
      H.eq(before_other, at("other"))
      H.eq("", at("gone"))
      local e = entries(dir)[#entries(dir)]
      H.ok(e.ok, "the fetch ran: " .. tostring(e.note))
      H.eq("fetch origin: 3 bookmarks", e.label)
      menu("F", "a")
      H.eq(H.sh(bare, "git rev-parse other"), at("other"))
      H.eq("fetch --all-remotes", entries(dir)[#entries(dir)].label)
    end,
  },
  {
    "jj: F then b fetches only the current bookmark",
    function()
      local dir = H.jj_repo()
      local bare = H.bare_remote(dir, true)
      H.sh(dir, "git push -q origin main feature")
      jj(dir, "git fetch")
      jj(dir, "bookmark track feature@origin")
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q feature && git commit -q --allow-empty -m on-feature && git push -q origin feature"
        .. " && git checkout -q main && git commit -q --allow-empty -m on-main && git push -q origin main")
      local function at(name)
        return jj(dir, ("log --no-graph -r 'remote_bookmarks(exact:%q, exact:\"origin\")' -T commit_id"):format(name))
      end
      local main_before = at("main")
      H.screen(dir)
      local lines = menu("F")
      H.contains(lines, "b    fetch only feature  · from origin")
      H.keys("b")
      H.settle()
      H.eq(H.sh(bare, "git rev-parse feature"), at("feature"))
      H.eq(main_before, at("main"), "main isn't fetched")
      H.eq("fetch feature@origin", entries(dir)[#entries(dir)].label)
      -- A bookmark that isn't on the remote keeps its row, saying why.
      jj(dir, "new feature")
      jj(dir, "bookmark create spike -r @")
      H.contains(menu("F"), "b    fetch only spike  · not on origin yet")
      local n = #entries(dir)
      H.keys("b")
      H.settle()
      H.eq(n, #entries(dir), "nothing was fetched")
      H.contains(H.notes, "spike isn't on origin yet, so there's nothing to fetch: P pushes it")
    end,
  },
  {
    "jj: W lists remote bookmark names without fetching and drops deleted ones",
    function()
      local dir = H.jj_repo()
      local bare = H.bare_remote(dir, true)
      H.sh(dir, "git push -q origin main feature main:refs/heads/a main:refs/heads/b")
      jj(dir, "git fetch")
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q -b c && git commit -q --allow-empty -m on-c && git push -q origin c && git push -q origin --delete b")
      H.screen(dir)
      H.not_contains(menu("F"), "refresh remote bookmark names") -- W does that now
      H.keys("q")
      H.keys("W")
      H.settle()
      local list = entries(dir)
      local ls
      for _, e in ipairs(list) do
        if e.label == "list branch names on origin" then
          ls = e
        end
      end
      H.ok(ls and ls.ok, "ls-remote ran")
      H.eq("4 branches · 1 not fetched · 1 gone", ls.note)
      H.eq("drop 1 bookmark gone from origin", list[#list].label)
      H.ok(list[#list].ok, "the drop ran: " .. tostring(list[#list].note))
      local names = jj(dir, "bookmark list --all-remotes -T 'if(remote, name ++ \"@\" ++ remote ++ \"\\n\", \"\")'")
      H.not_contains(vim.split(names, "\n"), "b@origin")
      H.not_contains(vim.split(names, "\n"), "c@origin")
      H.contains(vim.split(names, "\n"), "a@origin")
    end,
  },
  {
    "jj: W reloads the view once, and a load is one round of jj calls",
    function()
      local dir = H.jj_repo()
      H.bare_remote(dir, true)
      H.sh(dir, "git push -q origin main feature")
      jj(dir, "git fetch")
      local s = H.screen(dir)
      local cmds, real = {}, vim.system
      vim.system = function(cmd, ...)
        cmds[#cmds + 1] = cmd
        return real(cmd, ...)
      end
      local ok, err = pcall(function()
        H.keys("W")
        H.settle()
      end)
      vim.system = real
      assert(ok, err)
      local loads, remote_lists = 0, 0
      for _, cmd in ipairs(cmds) do
        local line = table.concat(cmd, " ")
        if cmd[1] == "jj" and line:find("bookmark list --all-remotes -T if(remote", 1, true) then
          loads = loads + 1
        end
        if cmd[1] == "jj" and (line:find("bookmark list -T", 1, true) or line:find("bookmark list --tracked", 1, true)) then
          loads = loads + 100 -- every bookmark comes from the one list
        end
        if cmd[1] == "jj" and line:find("git remote list", 1, true) then
          remote_lists = remote_lists + 1
        end
      end
      H.eq(1, loads, "one load after W")
      H.eq(0, remote_lists, "remotes come from git")
      H.contains(H.screen_lines(s), "⎇ feature")
    end,
  },
  {
    "jj: On origin lists bookmarks you don't have; W refreshes the names, f fetches one, t makes it yours",
    function()
      local dir = H.jj_repo()
      local bare = H.bare_remote(dir, true)
      H.sh(dir, "git push -q origin main feature")
      jj(dir, "git fetch")
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q -b newone && git commit -q --allow-empty -m on-newone && git push -q origin newone")
      local s = H.screen(dir)
      H.not_contains(H.screen_lines(s), "newone") -- nobody has asked the remote yet
      H.contains(H.screen_lines(s), "W lists the bookmarks on the remote")
      H.keys("W") -- asks the remote for its names
      H.settle()
      H.contains(H.screen_lines(s), "On origin 1")
      H.screen_goto(s, "⇡ newone ")
      H.ok(s:item_at().ref.unfetched, "newone is listed as not fetched")
      H.contains(cursor_hls(s), "RiftUnfetched")
      H.keys("<CR>")
      H.contains(H.notes, "newone@origin isn't fetched yet: f fetches it")
      -- f fetches it, and it stays on origin's side.
      H.keys("f")
      H.settle()
      H.screen_goto(s, "⇡ newone ")
      H.ok(not s:item_at().ref.unfetched, "newone is fetched now")
      H.contains(cursor_hls(s), "RiftRev")
      H.not_contains(H.screen_lines(s), "⎇ newone")
      -- t makes it yours: a bookmark of yours, in sync with origin.
      H.keys("t")
      H.settle()
      H.not_contains(H.screen_lines(s), "⇡ newone ")
      H.screen_goto(s, "⎇ newone")
      H.eq("newone@origin", s:item_at().ref.upstream)
    end,
  },
  {
    "jj: a fetched remote bookmark gets ↓ when the last names refresh saw it at a commit you don't have",
    function()
      local dir = H.jj_repo()
      local bare = H.bare_remote(dir, true)
      H.sh(dir, "git push -q origin main feature main:refs/heads/theirs")
      jj(dir, "git fetch")
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q theirs && git commit -q --allow-empty -m more && git push -q origin theirs")
      local s = H.screen(dir)
      H.keys("W")
      H.settle()
      H.ok(table.concat(H.screen_lines(s), "\n"):find("⇡ theirs%s+↓"), "theirs has ↓")
      H.screen_goto(s, "⇡ theirs ")
      H.keys("f")
      H.settle()
      H.ok(not table.concat(H.screen_lines(s), "\n"):find("⇡ theirs%s+↓"), "theirs lost its ↓")
      H.contains(H.screen_lines(s), "⇡ theirs ")
    end,
  },
  {
    "jj: f fetches just the bookmark under the cursor; on a local one, its remote bookmark",
    function()
      local dir = H.jj_repo()
      local bare = H.bare_remote(dir, true)
      -- Colocated, so git can push the bookmarks; jj picks them up on fetch.
      H.sh(dir, "git push -q origin main feature main:refs/heads/other")
      jj(dir, "git fetch")
      local other = H.tmpdir("other")
      H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q feature && git commit -q --allow-empty -m on-feature && git push -q origin feature"
        .. " && git checkout -q main && git commit -q --allow-empty -m on-main && git push -q origin main main:other")
      local function at(name)
        return jj(dir, ("log --no-graph -r 'remote_bookmarks(exact:%q, exact:\"origin\")' -T commit_id"):format(name))
      end
      local before_other = at("other")
      local s = H.screen(dir)
      -- A local bookmark fetches the remote bookmark it tracks, and nothing else.
      H.screen_goto(s, "⎇ feature")
      H.keys("f")
      H.settle()
      H.eq(H.sh(bare, "git rev-parse feature"), at("feature"))
      H.eq(before_other, at("other"))
      H.ok(at("main") ~= H.sh(bare, "git rev-parse main"), "main was fetched too")
      local e = entries(dir)[#entries(dir)]
      H.ok(e and e.ok, "the fetch ran")
      H.eq("fetch feature@origin", e.label)
      H.contains(H.side_lines(s), "✓ fetch feature@origin")
      -- A row on origin's side fetches itself, and only itself.
      local before_main = at("main")
      H.screen_goto(s, "⇡ other ")
      H.keys("f")
      H.settle()
      H.eq(H.sh(bare, "git rev-parse other"), at("other"))
      H.eq(before_main, at("main"))
      H.eq("fetch other@origin", entries(dir)[#entries(dir)].label)
      -- A bookmark that's on no remote says so.
      jj(dir, "bookmark create spike -r @-")
      require("rift.ops").refresh_all()
      H.settle()
      H.screen_goto(s, "⎇ spike")
      local n = #entries(dir)
      H.keys("f")
      H.settle()
      H.eq(n, #entries(dir), "nothing was fetched")
      H.contains(H.notes, "spike isn't on any remote yet: P pushes it")
    end,
  },
  {
    "the output pane prints the exact command under each result, with how long it took",
    function()
      local dir = H.jj_repo()
      H.bare_remote(dir, true)
      H.sh(dir, "git push -q origin main feature")
      jj(dir, "git fetch")
      local s = H.screen(dir)
      H.screen_goto(s, "⎇ feature")
      H.keys("f")
      H.settle()
      local e = entries(dir)[#entries(dir)]
      H.eq("jj git fetch -b exact:feature --remote exact:origin", e.cmd)
      H.ok(e.secs and e.secs >= 0, "it timed the run")
      local side = table.concat(H.side_lines(s), "\n")
      H.contains(side, "$ jj git fetch -b exact:feature --remote exact:origin")
      H.ok(side:find("✓ fetch feature@origin · [^\n]* · %d+%.%ds"), "the result line ends with the time:\n" .. side)
      -- O goes to the output pane, and ⏎ on the command line opens the full
      -- output, headed by what really ran.
      H.keys("O")
      H.eq(s.owin, vim.api.nvim_get_current_win())
      for lnum, l in ipairs(vim.api.nvim_buf_get_lines(s.obuf, 0, -1, false)) do
        if l:find("$ jj git fetch", 1, true) then
          vim.api.nvim_win_set_cursor(s.owin, { lnum, 0 })
        end
      end
      H.keys("<CR>")
      local float = vim.api.nvim_buf_get_lines(0, 0, -1, false)
      H.ok(float[1]:find("GIT_CONFIG_VALUE_%d=%-%-no%-tags"), float[1])
      H.contains(float[1], "jj --no-pager --color=never -R " .. dir .. " git fetch -b exact:feature --remote exact:origin")
      H.ok(float[2]:match("^took %d"), "the float says how long it took: " .. float[2])
      -- Words with spaces or quotes come out quoted, ready to paste.
      local out = require("rift.output")
      H.eq([[git commit -m 'it'\''s done' --all '']], out.shell_join({ "git", "commit", "-m", "it's done", "--all", "" }))
      H.eq("0.4s", out.elapsed({ started = 0, secs = 0.4 }))
      H.eq("2m 05s", out.elapsed({ started = 0, secs = 125 }))
    end,
  },
  {
    "jj and git: f fetches the branch without listing the remote's tags",
    function()
      for _, kind in ipairs({ "jj", "git" }) do
        local dir = kind == "jj" and H.jj_repo() or H.git_repo()
        local bare = H.bare_remote(dir, kind == "jj")
        H.sh(dir, "git push -q origin main feature")
        if kind == "jj" then
          jj(dir, "git fetch")
        else
          H.sh(dir, "git fetch -q origin")
        end
        -- The remote gains a commit on feature and a tag on it.
        local other = H.tmpdir("other")
        H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q feature && git commit -q --allow-empty -m more"
          .. " && git tag v9 && git push -q origin feature v9")
        local s = H.screen(dir)
        H.screen_goto(s, "⎇ feature")
        H.keys("f")
        H.settle()
        local e = entries(dir)[#entries(dir)]
        H.ok(e and e.ok, kind .. ": the fetch ran")
        H.eq(H.sh(bare, "git rev-parse feature"), H.sh(dir, "git rev-parse refs/remotes/origin/feature"))
        H.eq("", H.sh(dir, "git tag -l v9"), kind .. ": the tag stayed on the remote")
        pcall(H.reset)
      end
      -- Settings the user already passes in the environment stay first.
      vim.env.GIT_CONFIG_COUNT = "1"
      local env = require("rift.remote").fetch_env("up")
      vim.env.GIT_CONFIG_COUNT = nil
      H.eq("4", env.GIT_CONFIG_COUNT)
      H.eq("remote.up.tagOpt", env.GIT_CONFIG_KEY_1)
      H.eq("--no-tags", env.GIT_CONFIG_VALUE_1)
      H.eq(nil, env.GIT_CONFIG_KEY_0)
    end,
  },
  {
    "jj: <CR> starts a change on a bookmark, n makes one at @, D deletes",
    function()
      local dir = H.jj_repo()
      local s = H.screen(dir)
      H.screen_goto(s, "⎇ main")
      H.keys("<CR>")
      H.settle()
      H.eq(jj(dir, "log --no-graph -r main -T commit_id"), jj(dir, "log --no-graph -r @- -T commit_id"))
      -- The output pane logs it, with the new change's id; so does the note.
      local id = jj(dir, "log --no-graph -r @ -T 'change_id.shortest(8)'")
      local e = entries(dir)[#entries(dir)]
      H.eq("new change on main", e.label)
      H.eq("@ is now " .. id, e.note)
      H.contains(H.side_lines(s), "✓ new change on main · @ is now " .. id)
      H.contains(H.notes, "@ is now " .. id .. ", a new change on top of main")
      -- @ is empty now, so the bookmark goes on @-.
      local asked = H.input("topic", function()
        H.keys("n")
      end)
      H.contains(asked[1], "at @-")
      H.eq("main topic", jj(dir, "log --no-graph -r @- -T 'local_bookmarks.join(\" \")'"))
      H.screen_goto(s, "⎇ topic")
      asked = H.answer(true, function()
        H.keys("D")
      end)
      H.contains(asked[1], "Delete bookmark topic?")
      H.not_contains(H.screen_lines(s), "⎇ topic")
    end,
  },
  {
    "jj: origin's bookmarks load by name only, a page at a time; / searches them all",
    function()
      local dir = H.jj_repo()
      H.bare_remote(dir, true)
      many_remote(dir, 500)
      jj(dir, "git import")
      local s = H.screen(dir)
      local lines = H.screen_lines(s)
      H.contains(lines, "Bookmarks 2")
      H.contains(lines, "On origin 501")
      H.contains(lines, "Show more") -- a page at a time
      lines = search(s, "zeta")
      H.contains(lines, "⇡ zeta-special ")
      H.screen_goto(s, "⇡ zeta-special ")
      H.eq("main-2", s:item_at().ref.subject)
      H.ok(s:item_at().ref.date and s:item_at().ref.id, "a drawn row has its date and commit")
      H.not_contains(lines, "topic-")
      H.keys("<Esc>")
      H.contains(H.screen_lines(s), "On origin 501")
      search(s, "topic-77")
      H.screen_goto(s, "⇡ user/topic-77 ")
      -- Names only: the commit is looked up when it's needed.
      H.contains(H.side_lines(s), "main-2")
      H.keys("<CR>")
      H.eq(jj(dir, "log --no-graph -r main -T commit_id"), jj(dir, "log --no-graph -r @- -T commit_id"))
    end,
  },
  {
    "output: a summary for fetches, pushes and failures",
    function()
      local o = require("rift.output")
      H.eq("up to date", o.summarize("fetch", { code = 0, stdout = "", stderr = "" }))
      H.eq("2 refs updated", o.summarize("fetch", { code = 0, stdout = "", stderr = "From x\n   abc..def  main -> origin/main\n * [new branch]  x -> origin/x\n" }))
      H.eq("rejected, fetch first", o.summarize("push", { code = 1, stdout = "", stderr = "To x\n ! [rejected]        feature -> feature (fetch first)\nerror: failed to push some refs\n" }))
      H.eq("could not read from remote", o.summarize("fetch", { code = 128, stdout = "", stderr = "fatal: could not read from remote\n" }))
      H.eq("not on the remote", o.summarize("fetch", { code = 0, stdout = "", stderr = "Warning: No matching branches found on any specified/configured remote: gone\nNothing changed.\n" }))
      H.eq("up to date", o.summarize("push", { code = 0, stdout = "", stderr = "Everything up-to-date\n" }))
      H.eq("up to date", o.summarize("push", { code = 0, stdout = "", stderr = "Nothing changed.\n" }))
    end,
  },
  {
    "git: c on a branch opens its commits you don't have in the graph, and c there picks one",
    function()
      local dir = H.git_repo()
      local s = H.screen(dir)
      H.screen_goto(s, "⎇ main")
      H.keys("c")
      local l = require("rift.log").get()
      H.ok(l and l.revs == "HEAD..main", "log opened on HEAD..main")
      H.eq({ "main-2" }, vim.tbl_map(function(c)
        return c.subject
      end, l:commits()))
      H.log_goto(l, "main-2")
      H.keys("c")
      H.eq("main-2", git(dir, "log -1 --format=%s"))
      H.eq("f3", git(dir, "log -1 --format=%s HEAD~1"))
    end,
  },
  {
    "jj: c on a bookmark opens its changes you don't have in the graph, and c there picks one",
    function()
      if vim.fn.executable("jj") ~= 1 then
        return
      end
      local dir = H.jj_repo()
      local s = H.screen(dir)
      H.screen_goto(s, "⎇ main")
      H.keys("c")
      local l = require("rift.log").get()
      H.ok(l and l.revs and l.revs:find("main", 1, true), "log opened on main's changes")
      H.contains(vim.tbl_map(function(c)
        return c.subject
      end, l:commits()), "main-2")
      H.log_goto(l, "main-2")
      H.keys("c")
      H.eq("main-2", jj(dir, "log --no-graph -r @- -T description"))
      H.eq("f3", jj(dir, "log --no-graph -r @-- -T description"))
    end,
  },
  {
    "jj: a long bookmark name loses its middle, and the columns after it line up",
    function()
      if vim.fn.executable("jj") ~= 1 then
        return
      end
      local dir = H.jj_repo()
      local long = "nikhil/PLAT-48213-migrate-artifact-uploader-to-streaming-api"
      jj(dir, "bookmark create " .. long .. " -r main")
      local s = H.screen(dir)
      local rows = vim.tbl_filter(function(l)
        return l:find("⎇", 1, true)
      end, H.screen_lines(s))
      local cut
      for _, l in ipairs(rows) do
        if l:find("nikhil/PLAT", 1, true) then
          cut = l
        end
      end
      H.ok(cut and cut:find("…", 1, true) and cut:find("…[%w-]*api "), "the name keeps its start and end: " .. tostring(cut))
      H.ok(not cut:find(long, 1, true), "the whole name doesn't fit")
      -- The sync text starts at the same column on every row.
      local col
      for _, l in ipairs(rows) do
        local at = vim.fn.strdisplaywidth(l:match("^(.-)local") or "")
        col = col or at
        H.eq(col, at)
      end
      H.screen_goto(s, "nikhil/PLAT")
      H.eq(long, s:item_at().ref.name)
    end,
  },
  {
    "the list runs across the top, with the commits beside the output under it on a wide window and the output alone on a narrow one",
    function()
      local dir = H.git_repo()
      local s = H.screen(dir)
      local pos = api.nvim_win_get_position
      H.ok(s.owin and api.nvim_win_is_valid(s.owin), "there is an output pane")
      H.ok(s:side_visible(), "a wide window shows the commits")
      H.ok(pos(s.owin)[1] > pos(s.win)[1], "the output sits under the list")
      H.eq(pos(s.swin)[1], pos(s.owin)[1])
      H.ok(pos(s.swin)[2] < pos(s.owin)[2], "the commits sit left of the output")
      H.eq(vim.o.columns, api.nvim_win_get_width(s.win))
      H.ok(vim.wo[s.owin].winbar:find("output", 1, true), "the output pane says what it is")
      H.ok(vim.wo[s.swin].winbar:find("latest commits", 1, true), "the commits pane says what it is")
      H.contains(api.nvim_buf_get_lines(s.sbuf, 0, -1, false), "f3")
      -- A narrow window drops the commits and keeps the output.
      vim.o.columns = 100
      vim.cmd("doautocmd VimResized")
      H.settle()
      H.ok(s:valid(), "the view stays open")
      H.ok(not s:side_visible(), "no commits on a narrow window")
      H.ok(api.nvim_win_is_valid(s.owin), "the output stays")
      H.eq(vim.o.columns, api.nvim_win_get_width(s.owin))
      -- Wide again brings the commits back.
      vim.o.columns = 160
      vim.cmd("doautocmd VimResized")
      H.settle()
      H.ok(s:side_visible(), "the commits come back")
      H.contains(api.nvim_buf_get_lines(s.sbuf, 0, -1, false), "f3")
      -- Closing the commits pane yourself leaves the view open.
      api.nvim_win_close(s.swin, true)
      H.settle()
      H.ok(s:valid(), "the view stays open without the commits")
      H.eq(s.win, api.nvim_get_current_win())
    end,
  },
}

return cases
