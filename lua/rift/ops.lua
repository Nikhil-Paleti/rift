-- Repository operations that change history: edit a commit, finish or abort
-- that edit, start a new change, undo. Shared by the log and status views.
--
-- Editing a commit means different things in the two tools:
--   jj   `jj edit <rev>`: the commit becomes @ and its descendants follow your
--        changes automatically. Finishing goes back to where you were;
--        aborting restores the operation log to before the edit.
--   git  an interactive rebase that stops at the commit (`edit` in the todo).
--        Finishing amends your changes into it and continues the rebase;
--        aborting runs `git rebase --abort`.
local util = require("rift.util")

local M = {}

--- Ask a yes/no question. Tests replace this.
function M.confirm(msg)
  return vim.fn.confirm(msg, "&Yes\n&No", 2) == 1
end

--- Reload buffers changed on disk and the rift windows in this tab (logs move
--- their cursor to the new HEAD / @). Views in other tabs reload when
--- you go back to them: every jj command loads the whole repo view, so in a
--- monorepo four views reloading at once after each key made all of them slow.
function M.refresh_all()
  pcall(vim.cmd, "checktime")
  local here = vim.api.nvim_get_current_tabpage()
  for _, v in ipairs(require("rift.view").all()) do
    if v:valid() then
      if v.tab == here then
        v:refresh()
      else
        v.stale = true
      end
    end
  end
  -- The graph and the screens reload on TabEnter already.
  for _, l in ipairs(require("rift.log").all()) do
    if l.tab == here then
      l:refresh({ focus_head = true })
    end
  end
  for _, s in ipairs(require("rift.screen").all()) do
    if s.tab == here then
      s:refresh()
    end
  end
end

local function fail(what, res)
  local msg = util.first_line(res.stderr ~= "" and res.stderr or res.stdout):gsub("^error: ", ""):gsub("^Error: ", "")
  util.warn(what .. ": " .. msg)
end

local function exists(path)
  return vim.uv.fs_stat(path) ~= nil
end

local function read(path)
  local fh = io.open(path)
  if not fh then
    return nil
  end
  local s = fh:read("*a")
  fh:close()
  return vim.trim(s)
end

-- git ---------------------------------------------------------------------------

local function git_path(a, name)
  local res = a:run({ "rev-parse", "--git-path", name })
  local p = vim.trim(res.stdout)
  if p:sub(1, 1) ~= "/" then
    p = a.root .. "/" .. p
  end
  return p
end

local function git_commit_info(a, rev)
  local res = a:run({ "log", "-1", "--format=%H%x1f%h%x1f%s", rev })
  local id, short, subject = unpack(vim.split(vim.trim(res.stdout), "\31", { plain = true }))
  return { id = id, short = short, subject = subject }
end

--- The rebase git is in the middle of, if any.
local function git_state(a)
  local dir = git_path(a, "rebase-merge")
  if not exists(dir) then
    dir = git_path(a, "rebase-apply")
    if not exists(dir) then
      return nil
    end
  end
  local st = { kind = "rebase", dir = dir }
  st.branch = (read(dir .. "/head-name") or ""):gsub("^refs/heads/", "")
  local u = a:run({ "diff", "--name-only", "--diff-filter=U" })
  st.conflicts = #util.lines(u.stdout)
  st.editing = exists(dir .. "/amend") and st.conflicts == 0
  if st.editing then
    st.target = git_commit_info(a, "HEAD")
  else
    local stopped = read(dir .. "/stopped-sha")
    st.target = stopped and git_commit_info(a, stopped) or nil
  end
  return st
end

local SEQ_EDITOR = [[
awk -v full="$RIFT_EDIT_SHA" '($1 == "pick" || $1 == "p") && index(full, $2) == 1 { $1 = "edit" } { print }' "$1" > "$1.rift" && mv "$1.rift" "$1"
]]

local function sequence_editor()
  if not M._seq_editor or not exists(M._seq_editor) then
    local path = vim.fn.tempname() .. "-rift-edit.sh"
    vim.fn.writefile(vim.split(SEQ_EDITOR, "\n"), path)
    M._seq_editor = path
  end
  return "sh " .. vim.fn.shellescape(M._seq_editor)
end

local function git_edit(a, c)
  if git_state(a) then
    return util.warn("a rebase is already in progress: finish it with C or abort it with A")
  end
  if c.head then
    return util.notify(("%s is HEAD already: change files and commit with --amend"):format(c.short))
  end
  if a:run({ "merge-base", "--is-ancestor", c.id, "HEAD" }).code ~= 0 then
    return util.warn(c.short .. " is not on your branch")
  end
  local args = { "rebase", "--interactive", "--autostash" }
  local merges = a:run({ "rev-list", "--merges", "-n", "1", c.id .. "..HEAD" })
  if vim.trim(merges.stdout) ~= "" then
    args[#args + 1] = "--rebase-merges"
  end
  local parents = c.parents or {}
  args[#args + 1] = parents[1] or "--root"
  local res = a:run(args, {
    env = { GIT_SEQUENCE_EDITOR = sequence_editor(), GIT_EDITOR = "true", RIFT_EDIT_SHA = c.id },
  })
  local st = git_state(a)
  if not (st and st.editing) then
    if res.code ~= 0 then
      fail("couldn't start the edit", res)
    else
      util.warn("git didn't stop at " .. c.short)
    end
    return M.refresh_all()
  end
  util.notify(("editing %s %s: change files, then C amends and finishes, A aborts"):format(c.short, c.subject or ""))
  M.refresh_all()
  return true
end

local function git_finish(a)
  local st = git_state(a)
  if not st then
    return util.notify("no edit in progress")
  end
  if st.conflicts > 0 then
    return util.warn(("%d conflicted %s: resolve and stage them, then press C"):format(st.conflicts, st.conflicts == 1 and "file" or "files"))
  end
  local env = { GIT_EDITOR = "true" }
  local changed = a:run({ "diff", "--name-only", "HEAD" })
  local n = #util.lines(changed.stdout)
  if n > 0 then
    local add = a:run({ "add", "--update" })
    if add.code ~= 0 then
      return fail("couldn't stage your changes", add)
    end
    if st.editing then
      local amend = a:run({ "commit", "--amend", "--no-edit" }, { env = env })
      if amend.code ~= 0 then
        return fail("couldn't amend " .. (st.target and st.target.short or "the commit"), amend)
      end
    end
  end
  local res = a:run({ "rebase", "--continue" }, { env = env })
  local after = git_state(a)
  if after then
    if after.conflicts > 0 then
      util.warn(("the rebase stopped on %d conflicted %s"):format(after.conflicts, after.conflicts == 1 and "file" or "files"))
    elseif res.code ~= 0 then
      fail("the rebase stopped", res)
    end
  elseif res.code ~= 0 then
    fail("couldn't finish", res)
  else
    local what = st.target and st.target.short or "the commit"
    util.notify(n > 0 and ("amended %d %s into %s and finished"):format(n, n == 1 and "file" or "files", what) or ("finished editing " .. what))
  end
  M.refresh_all()
end

local function git_abort(a)
  local st = git_state(a)
  if not st then
    return util.notify("no edit in progress")
  end
  if not M.confirm("Abort the rebase? Changes made since it started are dropped.") then
    return
  end
  local res = a:run({ "rebase", "--abort" })
  if res.code ~= 0 then
    fail("couldn't abort", res)
  else
    util.notify("aborted, back to " .. (st.branch ~= "" and st.branch or "where you were"))
  end
  M.refresh_all()
end

-- jj ------------------------------------------------------------------------------
-- Commands that change the repo run with a snapshot (the `true` argument):
-- with --ignore-working-copy jj wouldn't update the files on disk.

local function jj_change(a, rev)
  local res = a:run({ "log", "--no-graph", "-r", rev, "-T", 'change_id ++ "\\n"' })
  if res.code ~= 0 then
    return nil
  end
  return util.lines(res.stdout)[1]
end

local function jj_op(a)
  local res = a:run({ "op", "log", "-n", "1", "--no-graph", "-T", 'id ++ "\\n"' })
  return util.lines(res.stdout)[1]
end

-- An edit in progress (e in the graph) is kept in .jj/rift-edit.json too, so C still
-- knows where to go back after Neovim restarts.
local function edit_file(a)
  return a.root .. "/.jj/rift-edit.json"
end

-- Read from disk every time (it's tiny), so a second Neovim on the same repo sees an
-- edit started in the first one, and one finished there.
local function edit_get(a)
  local ok, data = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(edit_file(a)), "\n"))
  end)
  return ok and type(data) == "table" and data or nil
end

local function edit_set(a, e)
  if e then
    pcall(vim.fn.writefile, { vim.json.encode(e) }, edit_file(a))
  else
    pcall(vim.fn.delete, edit_file(a))
  end
end

-- Whether the edit `e` is still going: @ is the change being edited, or a change made on
-- top of it since the edit started (c commits it and starts one; jj new by hand). Once
-- @ is anywhere else (back where it started, jj edit X, the change abandoned), the edit
-- is over: otherwise A would later restore an old operation, dropping all work since.
-- nil when jj can't tell.
local function edit_alive(a, e)
  local at = jj_change(a, "@")
  if not at or not e.target then
    return nil
  end
  if at == e.target then
    return true
  end
  local T = 'change_id ++ "\\n"'
  local res = a:run({ "log", "--no-graph", "-r", ("@ & present(%s)::"):format(e.target), "-T", T })
  if res.code ~= 0 then
    return nil
  elseif vim.trim(res.stdout) == "" then
    return false
  end
  -- The changes after the edited one, up to @: none of them may predate the edit.
  local ids = util.lines(a:run({ "log", "--no-graph", "-r", e.target .. "..@", "-T", T }).stdout)
  if #ids == 0 or not e.op then
    return #ids > 0
  end
  local old = a:run({ "--at-op", e.op, "log", "--no-graph", "-r", table.concat(vim.tbl_map(function(id)
    return ("present(%s)"):format(id)
  end, ids), " | "), "-T", T })
  if old.code ~= 0 then
    return false -- that operation is gone (jj op abandon): A couldn't restore it anyway
  end
  return vim.trim(old.stdout) == ""
end

local function jj_state(a)
  local e = edit_get(a)
  if not e then
    return nil
  end
  if edit_alive(a, e) == false then
    edit_set(a, nil)
    return nil
  end
  return { kind = "edit", target = { short = e.short, subject = e.subject }, back = e.back_short, editing = true, conflicts = 0 }
end

--- Whether a jj edit (e in the graph) is in progress here.
function M.editing(a)
  return a.kind == "jj" and jj_state(a) ~= nil
end

local function jj_edit(a, c)
  if c.wc then
    return util.notify(c.short .. " is your working copy already")
  end
  if c.immutable then
    return util.warn(c.short .. " is immutable (it's on trunk): n starts a new change on top of it instead")
  end
  local ok, err = a:snapshot()
  if not ok then
    return util.warn(err)
  end
  local op = jj_op(a)
  local back = jj_change(a, "@")
  local back_parent = jj_change(a, "@-")
  local target = jj_change(a, c.id)
  local res = a:run({ "edit", c.id }, true)
  if res.code ~= 0 then
    fail("couldn't edit " .. c.short, res)
    return M.refresh_all()
  end
  local prev = edit_get(a)
  edit_set(a, {
    target = target,
    -- Editing again from inside an edit keeps the original place to go back to.
    back = prev and prev.back or back,
    back_short = prev and prev.back_short or (back and back:sub(1, 8)),
    back_parent = prev and prev.back_parent or back_parent,
    op = prev and prev.op or op,
    short = c.short,
    subject = c.subject,
  })
  util.notify(("editing %s %s: your changes go straight into it, C goes back, A undoes the edit"):format(c.short, c.subject or ""))
  M.refresh_all()
  return true
end

local function jj_finish(a)
  local e = edit_get(a)
  if not (e and jj_state(a)) then
    return util.notify("no edit in progress")
  end
  a:snapshot()
  local res
  local back_alive = e.back and e.back ~= e.target and jj_change(a, e.back)
  if back_alive then
    res = a:run({ "edit", e.back }, true)
  else
    res = a:run({ "new", e.back_parent or e.target }, true)
  end
  if res.code ~= 0 then
    fail("couldn't go back", res)
  else
    edit_set(a, nil)
    util.notify(("finished editing %s"):format(e.short))
  end
  M.refresh_all()
end

local function jj_abort(a)
  local e = edit_get(a)
  if not (e and jj_state(a)) then
    return util.notify("no edit in progress")
  end
  if not M.confirm(("Undo the edit of %s? Every change made since it started is dropped."):format(e.short)) then
    return
  end
  local res = a:run({ "op", "restore", e.op }, true)
  if res.code ~= 0 then
    fail("couldn't undo the edit", res)
  else
    edit_set(a, nil)
    util.notify("undid the edit of " .. e.short)
  end
  M.refresh_all()
end

-- Public -----------------------------------------------------------------------------

--- What's in progress: nil, or { kind, editing, conflicts, target = { short, subject }, back? }.
function M.state(a)
  if a.kind == "jj" then
    return jj_state(a)
  end
  return git_state(a)
end

--- Start editing commit `c` (a graph commit).
function M.edit(a, c)
  util.spawn(function()
    if a.kind == "jj" then
      jj_edit(a, c)
    else
      git_edit(a, c)
    end
  end)
end

--- Start editing `c` from inside a coroutine; true when it worked.
function M.edit_now(a, c)
  if a.kind == "jj" then
    return jj_edit(a, c)
  end
  return git_edit(a, c)
end

function M.finish(a)
  util.spawn(function()
    if a.kind == "jj" then
      jj_finish(a)
    else
      git_finish(a)
    end
  end)
end

function M.abort(a)
  util.spawn(function()
    if a.kind == "jj" then
      jj_abort(a)
    else
      git_abort(a)
    end
  end)
end

--- jj: start a new empty change on top of `c`.
function M.new(a, c)
  if a.kind ~= "jj" then
    return util.notify("git has no new-on-top: e edits a commit in place")
  end
  util.spawn(function()
    a:snapshot()
    local res = a:run({ "new", c.id }, true)
    if res.code ~= 0 then
      fail("couldn't start a new change", res)
    else
      edit_set(a, nil)
      util.notify("new change on top of " .. c.short)
    end
    M.refresh_all()
  end)
end

--- jj: a new change right after `c`, inside its chain: what was on top of `c` moves onto
--- the new change, which becomes @.
function M.insert_after(a, c)
  if a.kind ~= "jj" then
    return util.notify("git has no insert-after: e on the commit below stops a rebase there; commit, then C")
  end
  util.spawn(function()
    a:snapshot()
    local res = a:run({ "new", "--insert-after", c.id }, true)
    if res.code ~= 0 then
      fail("couldn't insert a change after " .. c.short, res)
    else
      edit_set(a, nil)
      util.notify("new change after " .. c.short .. "; what was on top of it now sits on the new one")
    end
    M.refresh_all()
  end)
end

--- Operations a multi-step jj command did, by repo root: { before, after }.
--- Undo restores `before` while the repo is still at `after`.
M.groups = {}

function M.jj_op(a)
  return jj_op(a)
end

--- git: what `u` would undo, from the branch's reflog (HEAD's when detached).
local function git_last(a)
  local name = a:current_name()
  local ref = name ~= "HEAD" and name or "HEAD"
  local res = a:run({ "reflog", "-n", "2", "--format=%H%x1f%gs", ref })
  local entries = {}
  for _, l in ipairs(util.lines(res.stdout)) do
    local id, subject = unpack(vim.split(l, "\31", { plain = true }))
    entries[#entries + 1] = { id = id, subject = subject }
  end
  if #entries < 2 then
    return nil
  end
  return { ref = ref, what = entries[1].subject, to = entries[2].id }
end

local function git_undo(a)
  if git_state(a) then
    return util.warn("a rebase is in progress: A aborts it")
  end
  local last = git_last(a)
  if not last then
    return util.notify("nothing to undo")
  end
  local to = a:short(last.to)
  if not M.confirm(("Undo \"%s\"? %s goes back to %s; uncommitted changes are kept."):format(last.what, last.ref, to)) then
    return
  end
  local res = a:run({ "reset", "--keep", last.to })
  if res.code ~= 0 then
    return fail("couldn't undo", res)
  end
  util.notify(("undid \"%s\": %s is at %s"):format(last.what, last.ref, to))
  M.refresh_all()
end

--- Undo the last operation: jj's op log (a whole plan at once), or git's
--- branch reflog (`git reset --keep`, after asking).
function M.undo(a)
  util.spawn(function()
    if a.kind ~= "jj" then
      return git_undo(a)
    end
    a:snapshot()
    local group = M.groups[a.root]
    local res
    if group and jj_op(a) == group.after then
      res = a:run({ "op", "restore", group.before }, true)
      M.groups[a.root] = nil
      if res.code == 0 then
        util.notify("undid " .. group.what)
        return M.refresh_all()
      end
    else
      res = a:run({ "undo" }, true)
    end
    if res.code ~= 0 then
      fail("couldn't undo", res)
    else
      local msg = util.first_line(res.stderr ~= "" and res.stderr or res.stdout)
      util.notify(msg ~= "" and msg:gsub("^Undid", "undid") or "undid the last operation")
    end
    M.refresh_all()
  end)
end

return M
