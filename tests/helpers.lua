-- Test helpers: temporary git / jj repos, waiting for rift, and assertions.
local H = {}

local tmp_root = vim.fn.tempname() .. "-rift"
vim.fn.mkdir(tmp_root, "p")
H.tmp_root = tmp_root

local n = 0

--- Every vim.notify message of the current test (filled in by run.lua).
H.notes = {}

--- A stand-in for the open snacks picker that rift's keys get, for the picker opts `opts`
--- passed to Snacks.picker.pick. `typed` is what's in its search box. Changing it in
--- place (picker:find) shows up in opts.items and opts.title.
function H.fake_picker(opts, typed)
  return {
    opts = opts,
    title = opts.title,
    closed = false,
    input = {
      get = function()
        return typed or ""
      end,
      set = function(_, text)
        typed = text
      end,
    },
    close = function(self)
      self.closed = true
    end,
    find = function(self)
      opts.title = self.title
    end,
  }
end

local ENV = {
  GIT_AUTHOR_NAME = "Rift Test",
  GIT_AUTHOR_EMAIL = "rift@example.com",
  GIT_COMMITTER_NAME = "Rift Test",
  GIT_COMMITTER_EMAIL = "rift@example.com",
  GIT_CONFIG_GLOBAL = "/dev/null",
  GIT_CONFIG_NOSYSTEM = "1",
  JJ_USER = "Rift Test",
  JJ_EMAIL = "rift@example.com",
  JJ_CONFIG = tmp_root .. "/jj-config.toml",
}
for k, v in pairs(ENV) do
  vim.env[k] = v
end
local f = io.open(ENV.JJ_CONFIG, "w")
f:write('[ui]\npaginate = "never"\n[git]\nauto-local-bookmark = false\n')
f:close()

--- Run a shell command in `dir`; error with its output if it fails.
function H.sh(dir, cmd)
  local res = vim.system({ "sh", "-c", cmd }, { cwd = dir, text = true }):wait()
  if res.code ~= 0 then
    error(("command failed (%d): %s\n%s%s"):format(res.code, cmd, res.stdout or "", res.stderr or ""), 2)
  end
  return vim.trim(res.stdout or "")
end

function H.write(dir, path, content)
  local full = dir .. "/" .. path
  vim.fn.mkdir(vim.fs.dirname(full), "p")
  local fh = assert(io.open(full, "w"))
  fh:write(content)
  fh:close()
end

function H.read(dir, path)
  local fh = assert(io.open(dir .. "/" .. path))
  local s = fh:read("*a")
  fh:close()
  return s
end

function H.tmpdir(name)
  n = n + 1
  local dir = ("%s/%s-%d"):format(tmp_root, name or "repo", n)
  vim.fn.mkdir(dir, "p")
  return vim.uv.fs_realpath(dir)
end

--- A git repo:
---   main:    init (README.md, src/app.lua, src/util.lua, docs/guide.md)
---            main-2 (README.md)
---   feature: forks after init; f1 (src/app.lua), f2 (renames docs/guide.md -> docs/manual.md),
---            f3 (adds src/new.lua)
--- `origin/feature` is at f1, so "branch vs remote" shows f2 and f3.
--- The working tree on feature has src/util.lua edited and notes.txt untracked.
function H.git_repo()
  local dir = H.tmpdir("git")
  H.sh(dir, "git init -q -b main && git config commit.gpgsign false")
  H.write(dir, "README.md", "# demo\n")
  H.write(dir, "src/app.lua", "local M = {}\nfunction M.run()\n  return 1\nend\nreturn M\n")
  H.write(dir, "src/util.lua", "return { a = 1 }\n")
  H.write(dir, "docs/guide.md", "line 1\nline 2\nline 3\nline 4\nline 5\n")
  H.sh(dir, "git add -A && git commit -qm init")
  H.sh(dir, "git checkout -q -b feature")
  H.write(dir, "src/app.lua", "local M = {}\nfunction M.run()\n  return 2\nend\nreturn M\n")
  H.sh(dir, "git commit -qam f1")
  H.sh(dir, "git config remote.origin.url . && git config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'")
  H.sh(dir, "git update-ref refs/remotes/origin/feature HEAD && git config branch.feature.remote origin && git config branch.feature.merge refs/heads/feature")
  H.sh(dir, "git mv docs/guide.md docs/manual.md && git commit -qm f2")
  H.write(dir, "src/new.lua", "return 'new'\n")
  H.sh(dir, "git add -A && git commit -qm f3")
  H.sh(dir, "git checkout -q main")
  H.write(dir, "README.md", "# demo\n\nmain moved on\n")
  H.sh(dir, "git commit -qam main-2 && git update-ref refs/remotes/origin/main HEAD")
  H.sh(dir, "git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main")
  H.sh(dir, "git checkout -q feature")
  H.write(dir, "src/util.lua", "return { a = 2 }\n")
  H.write(dir, "notes.txt", "scratch\n")
  return dir
end

--- A colocated jj repo with the same shape as `git_repo`:
---   main bookmark at main-2, feature bookmark at f3, @ on top of f3 with
---   src/util.lua edited and notes.txt added.
function H.jj_repo()
  local dir = H.tmpdir("jj")
  H.sh(dir, "jj git init --colocate >/dev/null 2>&1")
  H.write(dir, "README.md", "# demo\n")
  H.write(dir, "src/app.lua", "local M = {}\nfunction M.run()\n  return 1\nend\nreturn M\n")
  H.write(dir, "src/util.lua", "return { a = 1 }\n")
  H.write(dir, "docs/guide.md", "line 1\nline 2\nline 3\nline 4\nline 5\n")
  H.sh(dir, "jj commit -m init 2>/dev/null")
  local init = H.sh(dir, "jj log --no-graph -r @- -T commit_id 2>/dev/null")
  H.write(dir, "README.md", "# demo\n\nmain moved on\n")
  H.sh(dir, "jj commit -m main-2 2>/dev/null && jj bookmark create main -r @- 2>/dev/null")
  H.sh(dir, "jj new " .. init .. " 2>/dev/null")
  H.write(dir, "src/app.lua", "local M = {}\nfunction M.run()\n  return 2\nend\nreturn M\n")
  H.sh(dir, "jj commit -m f1 2>/dev/null")
  H.sh(dir, "mv docs/guide.md docs/manual.md && jj commit -m f2 2>/dev/null")
  H.write(dir, "src/new.lua", "return 'new'\n")
  H.sh(dir, "jj commit -m f3 2>/dev/null && jj bookmark create feature -r @- 2>/dev/null")
  H.write(dir, "src/util.lua", "return { a = 2 }\n")
  H.write(dir, "notes.txt", "scratch\n")
  return dir
end

--- Wait until rift has no work in flight.
function H.settle(timeout)
  local util = require("rift.util")
  local ok = vim.wait(timeout or 10000, function()
    return util.pending == 0
  end, 10)
  if not ok then
    error("rift did not settle (" .. util.pending .. " pending)", 2)
  end
  -- Let scheduled callbacks run.
  vim.wait(20)
end

function H.view()
  return require("rift.view").get()
end

function H.keys(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
  H.settle()
end

--- The hint bar's text (the line above Neovim's statusline in a rift view).
function H.hints()
  return require("rift.hintbar").text()
end

function H.panel_lines(v)
  return vim.api.nvim_buf_get_lines((v or H.view()).panel_buf, 0, -1, false)
end

function H.paths(v)
  v = v or H.view()
  local out = {}
  for _, f in ipairs(v.files) do
    out[#out + 1] = f.status .. " " .. f.path .. (f.old_path and (" <- " .. f.old_path) or "")
  end
  table.sort(out)
  return out
end

function H.buf_text(win)
  return table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), "\n")
end

function H.find_line(v, pattern)
  for i, l in ipairs(H.panel_lines(v)) do
    if l:find(pattern) then
      return i
    end
  end
end

--- Move the panel cursor to the first row matching `pattern`.
function H.goto_row(v, pattern)
  local lnum = H.find_line(v, pattern)
  assert(lnum, "no panel row matching " .. pattern .. "\n" .. table.concat(H.panel_lines(v), "\n"))
  vim.api.nvim_set_current_win(v.wins.panel)
  vim.api.nvim_win_set_cursor(v.wins.panel, { lnum, 0 })
end

--- Close every rift view and get back to a single empty tab.
function H.reset()
  for _, v in ipairs(require("rift.view").all()) do
    pcall(function()
      v:close()
    end)
  end
  for _, l in ipairs(require("rift.log").all()) do
    pcall(function()
      l:close()
    end)
  end
  for _, s in ipairs(require("rift.screen").all()) do
    pcall(function()
      s:close()
    end)
  end
  require("rift.output").entries = {}
  require("rift.cmdlog").clear()
  require("rift.drawer").state = {}
  require("rift.drawer").wanted = false
  require("rift.drawer").roots = {}
  require("rift.ops").edits = {}
  H.settle()
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  vim.cmd("enew!")
  vim.cmd("silent! %bwipeout!")
  vim.cmd("cd " .. vim.fn.fnameescape(H.tmp_root))
end

function H.open(dir, args)
  vim.cmd("cd " .. vim.fn.fnameescape(dir))
  if args then
    vim.cmd("Rift " .. args)
  else
    require("rift").open({ kind = "working" })
  end
  H.settle()
  local v = H.view()
  assert(v, "rift view did not open")
  return v
end

--- Open the status view (:Rift) in `dir` and wait for it.
function H.status(dir)
  vim.cmd("cd " .. vim.fn.fnameescape(dir))
  vim.cmd("Rift")
  H.settle()
  local v = H.view()
  assert(v and v.mode == "status", "rift status did not open")
  return v
end

--- Open the commit graph in `dir` and wait for it.
function H.open_log(dir, args)
  vim.cmd("cd " .. vim.fn.fnameescape(dir))
  vim.cmd("RiftLog " .. (args or ""))
  H.settle()
  local l = require("rift.log").get()
  assert(l, "rift log did not open")
  return l
end

function H.log_lines(l)
  return vim.api.nvim_buf_get_lines((l or require("rift.log").get()).buf, 0, -1, false)
end

function H.preview_lines(l)
  return vim.api.nvim_buf_get_lines((l or require("rift.log").get()).sbuf, 0, -1, false)
end

--- Put the log cursor on the commit row whose subject is `subject`.
function H.log_goto(l, subject)
  vim.api.nvim_set_current_win(l.win)
  for lnum, item in pairs(l.line_map) do
    if item and item.kind == "commit" and l.rows[item.idx].commit.subject == subject then
      vim.api.nvim_win_set_cursor(l.win, { lnum, 0 })
      l:preview_at_cursor()
      H.settle()
      return lnum
    end
  end
  error("no log row for " .. subject .. "\n" .. table.concat(H.log_lines(l), "\n"))
end

--- Answer yes (or no) to rift's confirm prompts in `fn`.
function H.answer(yes, fn)
  local ops = require("rift.ops")
  local real = ops.confirm
  local asked = {}
  ops.confirm = function(msg)
    asked[#asked + 1] = msg
    return yes
  end
  local ok, err = pcall(fn)
  ops.confirm = real
  if not ok then
    error(err, 2)
  end
  return asked
end

--- Answer vim.ui.input prompts with `answer` (nil cancels) in `fn`.
function H.input(answer, fn)
  local real = vim.ui.input
  local asked = {}
  vim.ui.input = function(opts, cb)
    asked[#asked + 1] = opts.prompt
    cb(answer)
  end
  local ok, err = pcall(fn)
  vim.ui.input = real
  if not ok then
    error(err, 2)
  end
  return asked
end

--- Open the branches view (3) or the stash / op log (4) in `dir`.
function H.screen(dir, kind)
  vim.cmd("cd " .. vim.fn.fnameescape(dir))
  -- Wide enough for the branches view to show the commits beside the output.
  vim.o.columns = math.max(vim.o.columns, 160)
  vim.cmd(kind == "shelf" and "RiftStash" or "RiftBranches")
  H.settle()
  local s = require("rift.screen").get()
  assert(s and s.kind == (kind or "branches"), "rift " .. (kind or "branches") .. " did not open")
  return s
end

function H.screen_lines(s)
  return vim.api.nvim_buf_get_lines(s.buf, 0, -1, false)
end

--- The side pane's lines, then the output pane's (branches).
function H.side_lines(s)
  local lines = vim.api.nvim_buf_get_lines(s.sbuf, 0, -1, false)
  if s.obuf and vim.api.nvim_buf_is_valid(s.obuf) then
    vim.list_extend(lines, vim.api.nvim_buf_get_lines(s.obuf, 0, -1, false))
  end
  return lines
end

--- Put the cursor on the screen row whose text contains `text`.
function H.screen_goto(s, text)
  vim.api.nvim_set_current_win(s.win)
  for lnum, line in ipairs(H.screen_lines(s)) do
    if s.line_map[lnum] and line:find(text, 1, true) then
      vim.api.nvim_win_set_cursor(s.win, { lnum, 0 })
      s:on_cursor()
      H.settle()
      return lnum
    end
  end
  error("no row with " .. text .. "\n" .. table.concat(H.screen_lines(s), "\n"))
end

--- A bare repo to push to, set as `origin` of `dir`.
function H.bare_remote(dir, jj)
  local bare = H.tmpdir("remote") .. "/r.git"
  H.sh(vim.fs.dirname(bare), "git init -q --bare r.git")
  if jj then
    H.sh(dir, "jj git remote add origin " .. bare .. " 2>/dev/null")
  else
    H.sh(dir, "git remote set-url origin " .. bare)
  end
  return bare
end

-- Assertions ----------------------------------------------------------------------

local function show(x)
  return type(x) == "string" and x or vim.inspect(x)
end

function H.eq(expected, actual, msg)
  if not vim.deep_equal(expected, actual) then
    error(("%sexpected:\n%s\nactual:\n%s"):format(msg and (msg .. "\n") or "", show(expected), show(actual)), 2)
  end
end

function H.ok(cond, msg)
  if not cond then
    error(msg or "expected a truthy value", 2)
  end
end

function H.contains(haystack, needle, msg)
  if type(haystack) == "table" then
    haystack = table.concat(haystack, "\n")
  end
  if not haystack:find(needle, 1, true) then
    error(("%sexpected to find %q in:\n%s"):format(msg and (msg .. "\n") or "", needle, haystack), 2)
  end
end

function H.not_contains(haystack, needle, msg)
  if type(haystack) == "table" then
    haystack = table.concat(haystack, "\n")
  end
  if haystack:find(needle, 1, true) then
    error(("%sdid not expect %q in:\n%s"):format(msg and (msg .. "\n") or "", needle, haystack), 2)
  end
end

return H
