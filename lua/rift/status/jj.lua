-- The status view's jj operations (squash, split, move and discard).
local api = vim.api
local util = require("rift.util")
local hunks = require("rift.hunks")
local ops = require("rift.ops")
local common = require("rift.status.common")
local diff_sides = common.diff_sides
local selected_file = common.selected_file
local files_in = common.files_in
local picked = common.picked
local in_section = common.in_section
local after = common.after
local write_real = common.write_real

local function jj_fileset(path)
  return 'root-file:"' .. path:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

local function jj_fail(what, res)
  util.warn(what .. ": " .. util.first_line(res.stderr ~= "" and res.stderr or res.stdout):gsub("^Error: ", ""))
end

--- Save the real buffer if it has unsaved edits (jj reads the file on disk).
local function save_buf(view)
  local rbuf = api.nvim_win_get_buf(view.wins.right)
  if vim.bo[rbuf].modified and vim.bo[rbuf].buftype == "" then
    api.nvim_buf_call(rbuf, function()
      vim.cmd("silent write")
    end)
  end
end

-- Swaps in the partial file, squashes, and swaps the final one in, on the repo's own machine.
-- Output is held back until the file is whole again, and signals are ignored until then.
local SWAP_AND_RUN = [[
trap '' HUP INT TERM
file=$1; d=$(mktemp -d) || exit 1
cp "$2" "$d/partial" && cp "$3" "$d/full" && cp "$4" "$d/right" || { rm -rf "$d"; exit 1; }
shift 4
cat "$d/partial" > "$file" && "$@" > "$d/out" 2> "$d/err"
code=$?
if [ $code = 0 ]; then cat "$d/full" > "$file"; else cat "$d/right" > "$file"; fi
cat "$d/err" >&2; cat "$d/out"
rm -rf "$d"
exit $code
]]

--- Runs jj with `partial` in the file `abs`; then the file gets `full`, or `right` if jj failed.
local function run_with(a, abs, partial, full, right, args)
  local ferry = package.loaded.ferry
  if not (ferry and ferry.host(abs)) then
    vim.fn.writefile(partial, abs)
    local res = a:run(args, true)
    vim.fn.writefile(res.code == 0 and full or right, abs)
    return res
  end
  -- The repo is on another machine. Three steps could be cut off after the first by a lost
  -- connection, which would leave the partial file there, so it's one.
  local tmp, cmd = vim.fn.tempname(), a:cmd(args, true)
  local line = { "sh", "-c", SWAP_AND_RUN, "sh", abs }
  for name, lines in pairs({ partial = partial, full = full, right = right }) do
    vim.fn.writefile(lines, tmp .. "-" .. name)
  end
  for _, name in ipairs({ "partial", "full", "right" }) do
    line[#line + 1] = tmp .. "-" .. name
  end
  vim.list_extend(line, cmd)
  local res = util.system(line, { cwd = a.root, shown = cmd })
  for _, name in ipairs({ "partial", "full", "right" }) do
    vim.fn.delete(tmp .. "-" .. name)
  end
  return res
end

--- Move the selected hunks of @'s file into `into` (a revset): write the
--- parent plus the hunks to disk, squash that file, then put your full
--- version back. jj rebases everything in between.
--- opts.above: `into` is built on @, so @ ends with the rest of your version (the
--- hunks taken out): putting the full version back would leave them in @ too.
--- opts.keep: keep @ even if this empties it (its description and bookmarks stay).
local function jj_move_hunks(view, f, sel, into, label, opts)
  opts = opts or {}
  local a = view.adapter
  save_buf(view)
  local left, right, side, rbuf = diff_sides(view, sel)
  if not require("rift.view").writable(rbuf) then
    util.warn(f.path .. " is read-only here (open in another Neovim?): nothing changed")
    return false
  end
  local partial, n = hunks.move(left, right, side == "left" and "from" or "to", sel.l1, sel.l2)
  if not partial then
    util.notify("no change there")
    return false
  end
  local abs = util.join(a.root, f.path)
  local full = right
  if opts.above then
    full = hunks.move(right, left, side == "right" and "from" or "to", sel.l1, sel.l2) or right
  end
  local args = { "squash", "--into", into, "--use-destination-message" }
  -- Editing a commit (e in the graph): keep it even if this empties it, so it stays in
  -- the chain and C still goes back.
  if opts.keep or ops.editing(a) then
    args[#args + 1] = "--keep-emptied"
  end
  vim.list_extend(args, { "--", jj_fileset(f.path) })
  local res = run_with(a, abs, partial, full, right, args)
  if res.code ~= 0 then
    -- Record the restored file now, so an undo after this undoes the right thing.
    a:snapshot()
    jj_fail("couldn't " .. label, res)
    return false
  end
  -- No snapshot here: the status reload that follows snapshots in its own jj call,
  -- and each call is slow in a big repo.
  return n
end

local function jj_whole(view, into, label, files, opts)
  opts = opts or {}
  local a = view.adapter
  local f, section = selected_file(view)
  local list = files and picked({ files = files }, in_section("wc"))
  if list then
    -- picked with V
  elseif section == "wc" then
    list = files_in(view, "wc")
  elseif f and f.section == "wc" then
    list = { f }
  end
  if not list or #list == 0 then
    util.notify("nothing in @ there to " .. label)
    return false
  end
  save_buf(view)
  local args = { "squash", "--into", into, "--use-destination-message" }
  -- Editing a commit (e in the graph): keep it even if this empties it.
  if opts.keep or ops.editing(a) then
    args[#args + 1] = "--keep-emptied"
  end
  args[#args + 1] = "--"
  for _, x in ipairs(list) do
    args[#args + 1] = jj_fileset(x.path)
    if x.old_path then
      args[#args + 1] = jj_fileset(x.old_path)
    end
  end
  local res = a:run(args, true)
  if res.code ~= 0 then
    jj_fail("couldn't " .. label, res)
    return false
  end
  return #list
end

local function jj_squash(view, sel)
  util.spawn(function()
    local p = view.status_info.parent
    if p and p.immutable then
      return util.warn("@- is immutable (it's on trunk): S splits into a new change instead")
    end
    local n
    if sel and not sel.files then
      local f = view.files[view.current or 0]
      if not (f and f.section == "wc" and f.status ~= "D") then
        return util.notify("select lines in a file of @ to squash them")
      end
      n = jj_move_hunks(view, f, sel, "@-", "squash")
      if n then
        util.notify(("squashed %d %s into @- %s"):format(n, n == 1 and "hunk" or "hunks", p and p.short or ""))
      end
    else
      n = jj_whole(view, "@-", "squash", sel and sel.files)
      if n then
        util.notify(("squashed %d %s into @- %s"):format(n, n == 1 and "file" or "files", p and p.short or ""))
      end
    end
    after(view)
  end)
end

--- S: split the selection (or file) out into a new change before @.
local function jj_split(view, sel)
  local a = view.adapter
  local f = view.files[view.current or 0]
  local files = sel and sel.files
  if files then
    sel = nil
  end
  if sel and not (f and f.section == "wc" and f.status ~= "D") then
    return util.notify("select lines in a file of @ to split them out")
  end
  vim.ui.input({ prompt = "Describe the new change: " }, function(msg)
    if msg == nil then
      return
    end
    util.spawn(function()
      save_buf(view)
      local res = a:run({ "new", "--insert-before", "@", "--no-edit", "-m", msg }, true)
      if res.code ~= 0 then
        return jj_fail("couldn't create the new change", res)
      end
      local n
      if sel then
        n = jj_move_hunks(view, f, sel, "@-", "split")
      else
        n = jj_whole(view, "@-", "split", files)
      end
      if not n then
        a:run({ "undo" }, true)
      else
        util.notify(("split %d %s into a new change"):format(n, sel and (n == 1 and "hunk" or "hunks") or (n == 1 and "file" or "files")))
      end
      after(view)
    end)
  end)
end

--- m: move the selection (or file) into another change on the branch.
local function jj_move(view, sel)
  local a = view.adapter
  local f = view.files[view.current or 0]
  local files = sel and sel.files
  if files then
    sel = nil
  end
  if sel and not (f and f.section == "wc" and f.status ~= "D") then
    return util.notify("select lines in a file of @ to move them")
  end
  util.spawn(function()
    -- Changes above @ (built on it, like the later PRs in a stack) and below it.
    local above = a.above and a:above() or {}
    local below = vim.tbl_filter(function(c)
      return c.id ~= a.wc
    end, (a:log()))
    if #above + #below == 0 then
      return util.notify("no other changes on this branch")
    end
    local items = {}
    local function add(c, where)
      items[#items + 1] = {
        chunks = {
          { where == "above" and "↑ " or "↓ ", "RiftKey" },
          { c.short .. "  ", "RiftHash" },
          { c.subject ~= "(no description)" and c.subject or "(no description)", "RiftFile" },
          { "  " .. where, "RiftDim" },
        },
        commit = c,
        above = where == "above",
        preview_cmd = a:show_cmd(c.id),
      }
    end
    for i = #above, 1, -1 do
      add(above[i], "above")
    end
    for _, c in ipairs(below) do
      add(c, "below")
    end
    local paths = {}
    if files then
      for _, x in ipairs(files) do
        if x.section == "wc" then
          paths[#paths + 1] = x.path
        end
      end
    else
      local cur, section = selected_file(view)
      if section == "wc" then
        paths = vim.tbl_map(function(x)
          return x.path
        end, files_in(view, "wc"))
      elseif cur then
        paths = { cur.path }
      end
    end
    require("rift.picker").select(items, { title = "Rift: move into" }, function(item)
      util.spawn(function()
        -- Moving up: the changes in between lose these edits. If they touch the same
        -- files they'll conflict, so say so first.
        if item.above and #paths > 0 then
          local t = item.commit.change or item.commit.id
          local args = { "log", "--no-graph", "-r", ("(@..%s) ~ %s"):format(t, t), "-T", 'change_id.shortest(8) ++ "\n"', "--" }
          for _, p in ipairs(paths) do
            args[#args + 1] = jj_fileset(p)
          end
          local between = util.lines(a:run(args).stdout)
          if #between > 0 and not ops.confirm(("%s in between also %s these files, so moving up can leave %s conflicted (u undoes it). Move anyway?"):format(
            #between == 1 and between[1] or (#between .. " changes"),
            #between == 1 and "touches" or "touch",
            #between == 1 and "it" or "them"
          )) then
            return
          end
        end
        -- @ stays even when this empties it: moving work out shouldn't drop @'s
        -- description or move its bookmark.
        local opts = { above = item.above, keep = true }
        local n
        if sel then
          n = jj_move_hunks(view, f, sel, item.commit.change or item.commit.id, "move", opts)
        else
          n = jj_whole(view, item.commit.change or item.commit.id, "move", files, opts)
        end
        if n then
          util.notify(("moved into %s %s"):format(item.commit.short, item.commit.subject or ""))
        end
        after(view)
      end)
    end)
  end)
end

local function jj_discard(view, sel)
  local a = view.adapter
  util.spawn(function()
    if sel and not sel.files then
      local f = view.files[view.current or 0]
      if not (f and f.section == "wc" and f.status ~= "D") then
        return util.notify("select lines in a file of @ to discard them")
      end
      local left, right, side, rbuf = diff_sides(view, sel)
      local new, n = hunks.move(right, left, side == "right" and "from" or "to", sel.l1, sel.l2)
      if not new then
        return util.notify("no change there to discard")
      end
      if not ops.confirm(("Discard %d %s in %s? u undoes it."):format(n, n == 1 and "hunk" or "hunks", f.path)) then
        return
      end
      write_real(view, rbuf, new)
      return after(view)
    end
    local f, section = selected_file(view)
    local list = picked(sel, in_section("wc"))
    if list then
      -- picked with V
    elseif section == "wc" then
      list = files_in(view, "wc")
    elseif f and f.section == "wc" then
      list = { f }
    end
    if not list or #list == 0 then
      return util.notify("nothing in @ there to discard")
    end
    if not ops.confirm(("Discard the changes to %s in @? u undoes it."):format(#list == 1 and list[1].path or (#list .. " files"))) then
      return
    end
    local args = { "restore", "--" }
    for _, x in ipairs(list) do
      args[#args + 1] = jj_fileset(x.path)
    end
    local res = a:run(args, true)
    if res.code ~= 0 then
      jj_fail("couldn't discard", res)
    end
    after(view)
  end)
end

return {
  jj_fail = jj_fail,
  jj_squash = jj_squash,
  jj_split = jj_split,
  jj_move = jj_move,
  jj_discard = jj_discard,
}
