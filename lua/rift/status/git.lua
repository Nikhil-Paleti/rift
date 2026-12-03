-- The status view's git operations (stage, unstage, discard and friends).
local api = vim.api
local util = require("rift.util")
local hunks = require("rift.hunks")
local ops = require("rift.ops")
local common = require("rift.status.common")
local diff_sides = common.diff_sides
local content = common.content
local selected_file = common.selected_file
local files_in = common.files_in
local paths = common.paths
local picked = common.picked
local in_section = common.in_section
local after = common.after
local write_real = common.write_real

local function git_fail(what, res)
  util.warn(what .. ": " .. util.first_line(res.stderr ~= "" and res.stderr or res.stdout):gsub("^error: ", ""):gsub("^fatal: ", ""))
end

local function git_write_index(a, path, lines)
  local ls = a:run({ "ls-files", "-s", "--", path })
  local mode = ls.stdout:match("^(%d+)") or "100644"
  local hash = a:run({ "hash-object", "-w", "--stdin", "--path=" .. path }, { stdin = content(lines) })
  if hash.code ~= 0 then
    return false, hash
  end
  local res = a:run({ "update-index", "--add", "--cacheinfo", mode .. "," .. vim.trim(hash.stdout) .. "," .. path })
  return res.code == 0, res
end

--- s: stage the file / section under the cursor, or the selection in the diff.
local function git_stage(view, sel)
  local a = view.adapter
  util.spawn(function()
    if sel and not sel.files then
      local f = view.files[view.current or 0]
      if not (f and (f.section == "unstaged" or f.section == "untracked")) then
        return util.notify("select lines in an unstaged file to stage them")
      end
      if f.section == "untracked" then
        local res = a:run({ "add", "--", f.path })
        if res.code ~= 0 then
          return git_fail("couldn't stage " .. f.path, res)
        end
        return after(view)
      end
      local left, right, side = diff_sides(view, sel)
      local new, n = hunks.move(left, right, side == "left" and "from" or "to", sel.l1, sel.l2)
      if not new then
        return util.notify("no change there to stage")
      end
      local ok, res = git_write_index(a, f.path, new)
      if not ok then
        return git_fail("couldn't stage", res)
      end
      util.notify(("staged %d %s of %s"):format(n, n == 1 and "hunk" or "hunks", util.basename(f.path)))
      return after(view)
    end
    local list = picked(sel, in_section("unstaged", "untracked"))
    local f, section = selected_file(view)
    if list then
      f, section = nil, nil
    end
    if f and f.section == "conflicts" and not section then
      return require("rift.conflict").mark_resolved(view, f.path)
    end
    if section then
      list = section == "staged" and {} or files_in(view, section)
    elseif f then
      list = f.section ~= "staged" and { f } or {}
    end
    if not list or #list == 0 then
      return util.notify("nothing to stage there")
    end
    local res = a:run(vim.list_extend({ "add", "--all", "--" }, paths(list)))
    if res.code ~= 0 then
      return git_fail("couldn't stage", res)
    end
    after(view)
  end)
end

local function git_unstage(view, sel)
  local a = view.adapter
  util.spawn(function()
    local head = view.status_info.head.id
    if sel and not sel.files then
      local f = view.files[view.current or 0]
      if not (f and f.section == "staged") then
        return util.notify("select lines in a staged file to unstage them")
      end
      local left, right, side = diff_sides(view, sel)
      -- Staged diff: left HEAD, right index. Move the index back toward HEAD.
      local new, n = hunks.move(right, left, side == "right" and "from" or "to", sel.l1, sel.l2)
      if not new then
        return util.notify("no change there to unstage")
      end
      local ok, res = git_write_index(a, f.path, new)
      if not ok then
        return git_fail("couldn't unstage", res)
      end
      util.notify(("unstaged %d %s of %s"):format(n, n == 1 and "hunk" or "hunks", util.basename(f.path)))
      return after(view)
    end
    local f, section = selected_file(view)
    local list = picked(sel, in_section("staged"))
    if list then
      -- picked with V
    elseif section == "staged" then
      list = files_in(view, "staged")
    elseif f and f.section == "staged" then
      list = { f }
    end
    if not list or #list == 0 then
      return util.notify("nothing staged there")
    end
    local targets = {}
    for _, x in ipairs(list) do
      targets[#targets + 1] = x.path
      if x.old_path then
        targets[#targets + 1] = x.old_path
      end
    end
    local args = head and vim.list_extend({ "restore", "--staged", "--" }, targets) or vim.list_extend({ "rm", "--cached", "-q", "-r", "--" }, targets)
    local res = a:run(args)
    if res.code ~= 0 then
      return git_fail("couldn't unstage", res)
    end
    after(view)
  end)
end

local function delete_untracked(view, f)
  local abs = util.join(view.adapter.root, f.path)
  local buf = vim.fn.bufnr(abs)
  if buf > 0 then
    pcall(api.nvim_buf_delete, buf, { force = true })
  end
  vim.fn.delete(abs)
end

local function git_discard(view, sel)
  local a = view.adapter
  util.spawn(function()
    if sel and not sel.files then
      local f = view.files[view.current or 0]
      if not (f and f.section == "unstaged" and f.status ~= "D") then
        return util.notify("select lines in an unstaged file to discard them")
      end
      local left, right, side, rbuf = diff_sides(view, sel)
      local new, n = hunks.move(right, left, side == "right" and "from" or "to", sel.l1, sel.l2)
      if not new then
        return util.notify("no change there to discard")
      end
      if not ops.confirm(("Discard %d %s in %s? This can't be undone."):format(n, n == 1 and "hunk" or "hunks", f.path)) then
        return
      end
      write_real(view, rbuf, new)
      return after(view)
    end
    local f, section = selected_file(view)
    local list = picked(sel, in_section("staged", "unstaged", "untracked"))
    if list then
      -- picked with V
    elseif section then
      list = files_in(view, section)
    elseif f then
      list = { f }
    end
    if not list or #list == 0 then
      return util.notify("nothing to discard there")
    end
    -- Say what happens to each kind: untracked files (and staged new ones) are deleted.
    local deleted, reverted, staged = {}, {}, false
    for _, x in ipairs(list) do
      if x.section == "untracked" or (x.section == "staged" and x.status == "A") then
        deleted[#deleted + 1] = x.path
      else
        reverted[#reverted + 1] = x.path
        staged = staged or x.section == "staged"
      end
    end
    local function names(l)
      return #l == 1 and l[1] or (#l .. " files")
    end
    local parts = {}
    if #reverted > 0 then
      parts[#parts + 1] = ("discard the changes to %s%s"):format(names(reverted), staged and ", staged and unstaged" or "")
    end
    if #deleted > 0 then
      parts[#parts + 1] = ("delete %s (%s)"):format(names(deleted), #deleted == 1 and "untracked or new" or "untracked or new files")
    end
    local msg = table.concat(parts, " and ")
    if not ops.confirm(msg:sub(1, 1):upper() .. msg:sub(2) .. "? This can't be undone.") then
      return
    end
    for _, x in ipairs(list) do
      local res
      if x.section == "untracked" then
        delete_untracked(view, x)
      elseif x.section == "staged" then
        if x.status == "A" then
          res = a:run({ "rm", "--cached", "-q", "--", x.path })
          delete_untracked(view, x)
        else
          res = a:run({ "restore", "--staged", "--worktree", "--source=HEAD", "--", x.path })
        end
      else
        res = a:run({ "restore", "--", x.path })
      end
      if res and res.code ~= 0 then
        git_fail("couldn't discard " .. x.path, res)
      end
    end
    after(view)
  end)
end

local function git_stage_all(view)
  util.spawn(function()
    local res = view.adapter:run({ "add", "--all" })
    if res.code ~= 0 then
      return git_fail("couldn't stage", res)
    end
    after(view)
  end)
end

local function git_unstage_all(view)
  util.spawn(function()
    local res = view.status_info.head.id and view.adapter:run({ "reset", "-q" }) or view.adapter:run({ "rm", "-r", "-q", "--cached", "." })
    if res.code ~= 0 then
      return git_fail("couldn't unstage", res)
    end
    after(view)
  end)
end

return {
  git_stage = git_stage,
  git_unstage = git_unstage,
  git_discard = git_discard,
  git_stage_all = git_stage_all,
  git_unstage_all = git_unstage_all,
}
