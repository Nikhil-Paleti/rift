local H = require("tests.helpers")
local api = vim.api

local function sections(v)
  local out = {}
  for _, f in ipairs(v.files) do
    out[#out + 1] = f.section .. " " .. f.status .. " " .. f.path
  end
  table.sort(out)
  return out
end

local LONG = {}
for i = 1, 30 do
  LONG[#LONG + 1] = "line " .. i
end
local function long(edit)
  local lines = vim.deepcopy(LONG)
  for k, v in pairs(edit or {}) do
    lines[k] = v
  end
  return table.concat(lines, "\n") .. "\n"
end

--- A git repo with list.txt committed, then edited at lines 3 and 25.
local function git_hunks()
  local dir = H.git_repo()
  H.write(dir, "list.txt", long())
  H.sh(dir, "git add list.txt && git commit -qm list")
  H.write(dir, "list.txt", long({ [3] = "three", [25] = "twenty-five" }))
  return dir
end

--- Open `path` from the panel and put the cursor in the right diff window on `lnum`.
local function open_right(v, pattern, lnum)
  H.goto_row(v, pattern)
  H.keys("<CR>")
  api.nvim_set_current_win(v.wins.right)
  api.nvim_win_set_cursor(v.wins.right, { lnum, 0 })
end

--- The jj commands rift starts while `fn` runs (and rift settles), as argument strings
--- without the global flags.
local function jj_calls(fn)
  local calls, real = {}, vim.system
  vim.system = function(cmd, ...)
    if cmd[1] == "jj" then
      local args = {}
      for i = 2, #cmd do
        local x = cmd[i]
        if x == "-R" then
          args.skip = true
        elseif args.skip then
          args.skip = nil
        elseif not x:match("^%-%-no%-pager$") and not x:match("^%-%-color=") and x ~= "--ignore-working-copy" then
          args[#args + 1] = x
        end
      end
      calls[#calls + 1] = table.concat(args, " ")
    end
    return real(cmd, ...)
  end
  local ok, err = pcall(function()
    fn()
    H.settle()
  end)
  vim.system = real
  assert(ok, err)
  return calls
end

local function stub_input(answer)
  local real = vim.ui.input
  vim.ui.input = function(_, cb)
    cb(answer)
  end
  return function()
    vim.ui.input = real
  end
end

return {
  {
    "git: :Rift opens status with staged, unstaged and untracked sections",
    function()
      local dir = H.git_repo()
      H.write(dir, "README.md", "# demo\nmore\n")
      H.sh(dir, "git add README.md")
      local v = H.status(dir)
      H.eq({ "staged M README.md", "unstaged M src/util.lua", "untracked ? notes.txt" }, sections(v))
      local text = table.concat(H.panel_lines(v), "\n")
      H.contains(text, "Staged 1")
      H.contains(text, "Unstaged 1")
      H.contains(text, "Untracked 1")
      H.contains(text, "⎇ feature")
      H.contains(text, "↑2") -- f2 and f3 aren't on origin/feature
      -- A file's name comes first, its folder dimmed after it.
      H.contains(text, "util.lua  src")
      H.not_contains(text, "src/util.lua")
      -- A section's line shows its files' lines added and removed, in their right column.
      local function right_of(label)
        for row, line in ipairs(H.panel_lines(v)) do
          if line:find(label, 1, true) then
            local out = {}
            for _, m in ipairs(api.nvim_buf_get_extmarks(v.panel_buf, -1, { row - 1, 0 }, { row - 1, -1 }, { details = true })) do
              if m[4].virt_text_pos == "right_align" then
                for _, chunk in ipairs(m[4].virt_text) do
                  out[#out + 1] = chunk[1]
                end
              end
            end
            return vim.trim(table.concat(out))
          end
        end
      end
      H.eq("+1", right_of("Staged 1"))
      H.eq("", right_of("Untracked 1"), "untracked files have no counts to add up")
    end,
  },
  {
    "git: an unstaged file diffs the index against your real file",
    function()
      local dir = H.git_repo()
      local v = H.status(dir)
      H.goto_row(v, "util.lua")
      H.keys("<CR>")
      H.eq("return { a = 1 }", H.buf_text(v.wins.left))
      H.eq(dir .. "/src/util.lua", api.nvim_buf_get_name(api.nvim_win_get_buf(v.wins.right)))
    end,
  },
  {
    "git: s stages a file and u unstages it",
    function()
      local dir = H.git_repo()
      local v = H.status(dir)
      H.goto_row(v, "util.lua")
      H.keys("s")
      H.eq({ "staged M src/util.lua", "untracked ? notes.txt" }, sections(v))
      H.goto_row(v, "util.lua")
      H.keys("u")
      H.eq({ "unstaged M src/util.lua", "untracked ? notes.txt" }, sections(v))
      H.goto_row(v, "notes.txt")
      H.keys("s")
      H.eq("A  notes.txt", H.sh(dir, "git status --short notes.txt"))
    end,
  },
  {
    "git: s on a section header stages the whole section, S stages everything",
    function()
      local dir = H.git_repo()
      H.write(dir, "README.md", "# changed\n")
      local v = H.status(dir)
      H.goto_row(v, "Unstaged")
      H.keys("s")
      H.eq({ "staged M README.md", "staged M src/util.lua", "untracked ? notes.txt" }, sections(v))
      H.keys("S")
      H.eq({ "staged A notes.txt", "staged M README.md", "staged M src/util.lua" }, sections(v))
      H.keys("U")
      H.eq({ "unstaged M README.md", "unstaged M src/util.lua", "untracked ? notes.txt" }, sections(v))
    end,
  },
  {
    "git: <leader>s stages only the hunk under the cursor",
    function()
      local dir = git_hunks()
      local v = H.status(dir)
      open_right(v, "list.txt", 3)
      H.keys("<leader>s")
      H.eq(long({ [3] = "three" }), H.sh(dir, "git show :list.txt") .. "\n")
      H.eq(long({ [3] = "three", [25] = "twenty-five" }), H.read(dir, "list.txt"))
      local s = sections(v)
      H.contains(s, "staged M list.txt")
      H.contains(s, "unstaged M list.txt")
    end,
  },
  {
    "git: selected added lines stage on their own",
    function()
      local dir = H.git_repo()
      H.write(dir, "list.txt", long())
      H.sh(dir, "git add list.txt && git commit -qm list")
      local lines = vim.deepcopy(LONG)
      table.insert(lines, 11, "new a")
      table.insert(lines, 12, "new b")
      table.insert(lines, 13, "new c")
      H.write(dir, "list.txt", table.concat(lines, "\n") .. "\n")
      local v = H.status(dir)
      open_right(v, "list.txt", 12)
      H.keys("Vs")
      local staged = vim.split(H.sh(dir, "git show :list.txt"), "\n")
      H.eq("new b", staged[11])
      H.eq("line 11", staged[12])
      H.eq(31, #staged)
    end,
  },
  {
    "git: a staged hunk unstages from the staged diff",
    function()
      local dir = git_hunks()
      H.sh(dir, "git add list.txt")
      local v = H.status(dir)
      open_right(v, "list.txt", 25)
      H.keys("<leader>u")
      H.eq(long({ [3] = "three" }), H.sh(dir, "git show :list.txt") .. "\n")
    end,
  },
  {
    "git: x discards a hunk after asking, and a file",
    function()
      local dir = git_hunks()
      local v = H.status(dir)
      open_right(v, "list.txt", 25)
      local asked = H.answer(true, function()
        H.keys("<leader>x")
      end)
      H.eq(1, #asked)
      H.eq(long({ [3] = "three" }), H.read(dir, "list.txt"))
      H.goto_row(v, "util.lua")
      asked = H.answer(false, function()
        H.keys("x")
      end)
      H.eq(1, #asked)
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
      H.answer(true, function()
        H.keys("x")
      end)
      H.eq("return { a = 1 }\n", H.read(dir, "src/util.lua"))
    end,
  },
  {
    "git: c opens the editor and :w commits what's staged",
    function()
      local dir = H.git_repo()
      local v = H.status(dir)
      H.goto_row(v, "util.lua")
      H.keys("s")
      H.keys("c")
      local ed = require("rift.editor").current
      H.ok(ed, "editor opened")
      H.eq("gitcommit", vim.bo[ed.buf].filetype)
      H.contains(table.concat(api.nvim_buf_get_lines(ed.buf, 0, -1, false), "\n"), "#   M  src/util.lua")
      api.nvim_buf_set_lines(ed.buf, 0, 1, false, { "Bump a" })
      vim.cmd("stopinsert")
      vim.cmd("write")
      H.settle()
      H.eq("Bump a", H.sh(dir, "git log -1 --format=%s"))
      H.eq(nil, require("rift.editor").current)
      H.eq({ "untracked ? notes.txt" }, sections(v))
    end,
  },
  {
    "git: c with nothing staged commits every tracked change",
    function()
      local dir = H.git_repo()
      local v = H.status(dir)
      H.keys("c")
      local ed = require("rift.editor").current
      H.contains(table.concat(api.nvim_buf_get_lines(ed.buf, 0, -1, false), "\n"), "like -a")
      api.nvim_buf_set_lines(ed.buf, 0, 1, false, { "All of it" })
      H.keys("<Esc><C-s>")
      H.eq("All of it", H.sh(dir, "git log -1 --format=%s"))
      H.eq("", H.sh(dir, "git status --short --untracked-files=no"))
    end,
  },
  {
    "git: q keeps a draft and d rewords HEAD",
    function()
      local dir = H.git_repo()
      local v = H.status(dir)
      H.goto_row(v, "util.lua")
      H.keys("s")
      H.keys("c")
      local ed = require("rift.editor").current
      api.nvim_buf_set_lines(ed.buf, 0, 1, false, { "half written" })
      H.keys("<Esc>q")
      H.eq(nil, require("rift.editor").current)
      H.keys("c")
      ed = require("rift.editor").current
      H.eq("half written", api.nvim_buf_get_lines(ed.buf, 0, 1, false)[1])
      H.keys("<Esc>q")
      H.keys("d")
      ed = require("rift.editor").current
      H.eq("f3", api.nvim_buf_get_lines(ed.buf, 0, 1, false)[1])
      api.nvim_buf_set_lines(ed.buf, 0, 1, false, { "f3, reworded" })
      H.keys("<C-s>")
      H.eq("f3, reworded", H.sh(dir, "git log -1 --format=%s"))
      -- The staged change is still staged, not folded into the reword.
      H.eq("M  src/util.lua", H.sh(dir, "git status --short src/util.lua"))
    end,
  },
  {
    "git: <CR> on a section folds it, and 2 opens the graph",
    function()
      local dir = H.git_repo()
      local v = H.status(dir)
      H.goto_row(v, "Untracked")
      H.keys("<CR>")
      H.ok(not H.find_line(v, "notes.txt"), "untracked folded")
      H.keys("<CR>")
      H.ok(H.find_line(v, "notes.txt"), "untracked open again")
      H.keys("2")
      H.ok(require("rift.log").get(), "log opened")
    end,
  },
  -- jj --------------------------------------------------------------------------
  {
    "jj: status shows @ and its parent, and s squashes a file into @-",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      local v = H.status(dir)
      H.eq({ "parent A src/new.lua", "wc A notes.txt", "wc M src/util.lua" }, sections(v))
      local text = table.concat(H.panel_lines(v), "\n")
      H.contains(text, "Working copy @ 2")
      H.contains(text, "f3")
      H.goto_row(v, "util.lua")
      H.keys("s")
      H.eq("return { a = 2 }", H.sh(dir, "jj file show -r @- src/util.lua 2>/dev/null"))
      H.eq({ "parent A src/new.lua", "parent M src/util.lua", "wc A notes.txt" }, sections(v))
      H.eq("f3", H.sh(dir, "jj log --no-graph -r @- -T description 2>/dev/null"))
    end,
  },
  {
    "jj: <leader>s squashes one hunk into @- and keeps the rest in @",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      H.write(dir, "list.txt", long())
      H.sh(dir, "jj commit -m list 2>/dev/null")
      H.write(dir, "list.txt", long({ [3] = "three", [25] = "twenty-five" }))
      local v = H.status(dir)
      open_right(v, "list.txt", 25)
      H.keys("<leader>s")
      H.eq(long({ [25] = "twenty-five" }), H.sh(dir, "jj file show -r @- list.txt 2>/dev/null") .. "\n")
      H.eq(long({ [3] = "three", [25] = "twenty-five" }), H.read(dir, "list.txt"))
      H.eq(long({ [3] = "three", [25] = "twenty-five" }), H.sh(dir, "jj file show -r @ list.txt 2>/dev/null") .. "\n")
      H.eq("list", H.sh(dir, "jj log --no-graph -r @- -T description 2>/dev/null"))
    end,
  },
  {
    "jj: in a repo on another machine, <leader>s on a hunk is one command",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      H.write(dir, "list.txt", long())
      H.sh(dir, "jj commit -m list 2>/dev/null")
      local mine = long({ [3] = "three", [25] = "twenty-five" })
      H.write(dir, "list.txt", mine)
      local v = H.status(dir)
      open_right(v, "list.txt", 25)
      local ferry, writefile, system = package.loaded.ferry, vim.fn.writefile, vim.system
      package.loaded.ferry = package.loaded.ferry or { host = function() return "vm" end }
      local wrote, killed
      vim.fn.writefile = function(lines, path, ...)
        wrote = wrote or path == dir .. "/list.txt"
        return writefile(lines, path, ...)
      end
      vim.system = function(cmd, ...)
        local obj = system(cmd, ...)
        if cmd[1] == "sh" then
          -- Told to stop while the partial file is in place, as when the connection goes.
          local timer = vim.uv.new_timer()
          timer:start(0, 1, function()
            local f = io.open(dir .. "/list.txt")
            local text = f and f:read("*a")
            if f then
              f:close()
            end
            if text ~= mine then
              killed = true
              obj:kill("sigterm")
              timer:close()
            end
          end)
        end
        return obj
      end
      local ok, err = pcall(function()
        H.keys("<leader>s")
        H.settle()
      end)
      package.loaded.ferry, vim.fn.writefile, vim.system = ferry, writefile, system
      assert(ok, err)
      H.ok(killed, "stopped halfway")
      H.ok(not wrote, "the file is only written by that script")
      H.eq(mine, H.read(dir, "list.txt"))
      H.eq(long({ [25] = "twenty-five" }), H.sh(dir, "jj file show -r @- list.txt 2>/dev/null") .. "\n")
      H.eq(mine, H.read(dir, "list.txt"))
    end,
  },
  {
    "jj: <leader>s on a hunk snapshots twice: the squash, then the status reload",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      H.write(dir, "list.txt", long())
      H.sh(dir, "jj commit -m list 2>/dev/null")
      H.write(dir, "list.txt", long({ [3] = "three", [25] = "twenty-five" }))
      local v = H.status(dir)
      open_right(v, "list.txt", 25)
      local snaps, real = {}, vim.system
      vim.system = function(cmd, ...)
        if cmd[1] == "jj" and not vim.tbl_contains(cmd, "--ignore-working-copy") then
          snaps[#snaps + 1] = table.concat(cmd, " ")
        end
        return real(cmd, ...)
      end
      local ok, err = pcall(function()
        H.keys("<leader>s")
        H.settle()
      end)
      vim.system = real
      assert(ok, err)
      H.eq(2, #snaps, table.concat(snaps, "\n"))
      H.ok(snaps[1]:find("squash", 1, true), snaps[1])
      H.eq(long({ [3] = "three", [25] = "twenty-five" }), H.sh(dir, "jj file show -r @ list.txt 2>/dev/null") .. "\n")
      H.eq(long({ [25] = "twenty-five" }), H.sh(dir, "jj file show -r @- list.txt 2>/dev/null") .. "\n")
    end,
  },
  {
    "jj: S splits the selection into a new change before @",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      H.write(dir, "list.txt", long())
      H.sh(dir, "jj commit -m list 2>/dev/null")
      H.write(dir, "list.txt", long({ [3] = "three", [25] = "twenty-five" }))
      local v = H.status(dir)
      open_right(v, "list.txt", 3)
      local restore = stub_input("third line")
      H.keys("VS")
      restore()
      H.eq("third line", H.sh(dir, "jj log --no-graph -r @- -T description 2>/dev/null"))
      H.eq("list", H.sh(dir, "jj log --no-graph -r @-- -T description 2>/dev/null"))
      H.eq(long({ [3] = "three" }), H.sh(dir, "jj file show -r @- list.txt 2>/dev/null") .. "\n")
      H.eq(long({ [3] = "three", [25] = "twenty-five" }), H.read(dir, "list.txt"))
    end,
  },
  {
    "jj: V over files in the panel, then S splits just those into a new change",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      H.write(dir, "extra.txt", "more\n")
      local v = H.status(dir)
      local l1, l2 = H.find_line(v, "extra.txt"), H.find_line(v, "notes.txt")
      H.goto_row(v, "extra.txt")
      local restore = stub_input("two files")
      H.keys("V" .. (l2 - l1) .. "jS")
      restore()
      H.eq("two files", H.sh(dir, "jj log --no-graph -r @- -T description 2>/dev/null"))
      H.eq("extra.txt\nnotes.txt", H.sh(dir, "jj diff --name-only -r @- 2>/dev/null"))
      H.eq("src/util.lua", H.sh(dir, "jj diff --name-only -r @ 2>/dev/null"))
    end,
  },
  {
    "jj: t marks files that aren't next to each other, S splits just those, T clears",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      H.write(dir, "extra.txt", "more\n")
      local v = H.status(dir)
      H.goto_row(v, "extra.txt")
      H.keys("t")
      H.goto_row(v, "util.lua")
      H.keys("t")
      H.contains(H.hints(v), "2 marked")
      H.goto_row(v, "notes.txt")
      H.keys("tT") -- T clears every mark
      H.not_contains(H.hints(v), "marked")
      H.goto_row(v, "extra.txt")
      H.keys("t")
      H.goto_row(v, "util.lua")
      H.keys("t")
      H.goto_row(v, "util.lua")
      H.keys("t") -- t again unmarks (then the cursor moves on a row)
      H.not_contains(H.hints(v), "2 marked")
      H.goto_row(v, "util.lua")
      H.keys("t")
      H.goto_row(v, "notes.txt") -- the cursor on another file doesn't matter once files are marked
      local restore = stub_input("first and last")
      H.keys("S")
      restore()
      H.eq("first and last", H.sh(dir, "jj log --no-graph -r @- -T description 2>/dev/null"))
      H.eq("extra.txt\nsrc/util.lua", H.sh(dir, "jj diff --name-only -r @- 2>/dev/null"))
      H.eq("notes.txt", H.sh(dir, "jj diff --name-only -r @ 2>/dev/null"))
      H.not_contains(H.hints(v), "marked") -- used up
    end,
  },
  {
    "? in the panel lists the panel's keys; ? in the diff lists the diff's",
    function()
      local v = H.status(H.git_repo())
      local help = require("rift.help")
      local real, shown = help.open, nil
      help.open = function(_, spec)
        shown = table.concat(help.lines(spec), "\n")
      end
      local ok, err = pcall(function()
        H.goto_row(v, "util.lua")
        H.keys("?")
        H.contains(shown, "stage")
        H.contains(shown, "mark the file")
        H.not_contains(shown, "v s")
        H.not_contains(shown, "<leader>s")
        vim.api.nvim_set_current_win(v.wins.right)
        H.keys("?")
        H.contains(shown, "Lines and hunks")
        H.contains(shown, "v s")
        H.contains(shown, "<leader>u")
        H.not_contains(shown, "commit")
        H.not_contains(shown, "mark the file")
      end)
      help.open = real
      assert(ok, err)
    end,
  },
  {
    "git: a file open in another Neovim opens read-only, and x won't change it",
    function()
      local dir = git_hunks()
      local swapdir = H.tmpdir("swap")
      local saved = { vim.o.swapfile, vim.o.directory, vim.o.updatecount }
      -- The test runner has no swap files (headless: updatecount 0); a real Neovim does.
      vim.o.swapfile, vim.o.updatecount = true, 200
      vim.o.directory = swapdir .. "//"
      local other = vim.system({ "nvim", "--headless", "--clean", "--cmd", "set directory=" .. swapdir .. "//", dir .. "/list.txt" }, { stdin = true })
      local function cleanup()
        pcall(other.kill, other, 9)
        vim.o.swapfile, vim.o.directory, vim.o.updatecount = saved[1], saved[2], saved[3]
      end
      local made = vim.wait(10000, function()
        return #vim.fn.glob(swapdir .. "/*", false, true) > 0
      end, 20)
      local ok, err = pcall(function()
        H.ok(made, "the other Neovim made a swap file")
        local v = H.status(dir)
        open_right(v, "list.txt", 3)
        local buf = api.nvim_win_get_buf(v.wins.right)
        H.ok(vim.bo[buf].readonly, "read-only")
        H.ok(not vim.bo[buf].modifiable, "not modifiable")
        H.answer(true, function()
          H.keys("Vx")
          H.settle()
        end)
        H.eq(long({ [3] = "three", [25] = "twenty-five" }), H.read(dir, "list.txt"))
      end)
      cleanup()
      if not ok then
        error(err, 0)
      end
    end,
  },
  {
    "the hint bar sits at the bottom, follows focus and never keeps it",
    function()
      local v = H.status(H.git_repo())
      local bar = require("rift.hintbar").win()
      H.ok(bar and vim.api.nvim_win_is_valid(bar), "hint bar open")
      H.eq(1, vim.api.nvim_win_get_height(bar))
      H.eq("", vim.wo[v.wins.panel].winbar, "no keys over the panel")
      H.goto_row(v, "util.lua")
      H.settle()
      H.contains(H.hints(v), "s stage")
      H.contains(H.hints(v), "t mark")
      vim.api.nvim_set_current_win(v.wins.right)
      H.settle()
      H.contains(H.hints(v), "v s stage lines")
      H.not_contains(H.hints(v), "t mark")
      -- Help is ? in the diff too; g? is Vim's rot13 there.
      H.contains(H.hints(v), "? keys")
      H.not_contains(H.hints(v), "g?")
      vim.api.nvim_set_current_win(bar)
      H.settle()
      H.ok(vim.api.nvim_get_current_win() ~= bar, "focus leaves the bar")
      -- The commit editor is a centred popup with its keys on the border, and
      -- the bar stays at the bottom.
      vim.api.nvim_set_current_win(v.wins.panel)
      H.keys("c")
      H.settle()
      local ed = require("rift.editor").current
      local cfg = vim.api.nvim_win_get_config(ed.win)
      H.eq("editor", cfg.relative)
      H.eq(ed.win, vim.api.nvim_get_current_win())
      local footer = table.concat(vim.tbl_map(function(c)
        return c[1]
      end, cfg.footer), "")
      H.contains(footer, "<C-s> commit")
      H.contains(footer, "q cancel")
      local rows = {}
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        rows[#rows + 1] = { w, vim.api.nvim_win_get_position(w)[1] }
      end
      table.sort(rows, function(x, y)
        return x[2] > y[2]
      end)
      H.eq(require("rift.hintbar").win(), rows[1][1], "the bar is the lowest window")
      vim.cmd("stopinsert")
      H.keys("<Esc>q")
    end,
  },
  {
    "git: V over files in the panel, then s stages them all, across sections",
    function()
      local dir = H.git_repo()
      local v = H.status(dir)
      local l1, l2 = H.find_line(v, "util.lua"), H.find_line(v, "notes.txt")
      H.goto_row(v, l1 < l2 and "util.lua" or "notes.txt")
      H.keys("V" .. math.abs(l2 - l1) .. "js")
      H.eq("A  notes.txt\nM  src/util.lua", H.sh(dir, "git status --porcelain --untracked-files=all"))
    end,
  },
  {
    "jj: e, then m the commit's only file away keeps the commit, and C still goes back (even after a restart)",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      local start = H.sh(dir, "jj log --no-graph -r @ -T change_id 2>/dev/null")
      local l = H.open_log(dir)
      H.log_goto(l, "f1")
      H.keys("e")
      H.settle()
      H.eq("f1", H.sh(dir, "jj log --no-graph -r @ -T 'description.first_line()' 2>/dev/null"))
      local v = H.status(dir)
      H.goto_row(v, "app.lua")
      local real = vim.ui.select
      vim.ui.select = function(items, opts, cb)
        for _, it in ipairs(items) do
          if opts.format_item(it):find("f3", 1, true) then
            return cb(it)
          end
        end
      end
      H.keys("m")
      H.settle()
      vim.ui.select = real
      -- f1 is empty now but still there, still @, still being edited.
      H.eq("f1", H.sh(dir, "jj log --no-graph -r @ -T 'description.first_line()' 2>/dev/null"))
      H.eq("", H.sh(dir, "jj diff --name-only -r @ 2>/dev/null"))
      -- A restart forgets what's in memory; the edit is on disk too.
      require("rift.ops").edits = {}
      vim.api.nvim_set_current_win(v.wins.panel)
      H.keys("C")
      H.settle()
      H.eq(start, H.sh(dir, "jj log --no-graph -r @ -T change_id 2>/dev/null"), "back where it started")
      H.eq(0, vim.fn.filereadable(dir .. "/.jj/rift-edit.json"), "the edit record is gone")
    end,
  },
  {
    "jj: m moves a file up a chain: from the change being edited into one above it",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      -- Edit f1 (it changed src/app.lua); f2 and f3 sit above it.
      H.sh(dir, [[jj edit 'description(exact:"f1
")' 2>/dev/null]])
      local v = H.status(dir)
      H.goto_row(v, "app.lua")
      local real_select, real_confirm = vim.ui.select, require("rift.ops").confirm
      local offered, asked = {}, false
      require("rift.ops").confirm = function()
        asked = true
        return true
      end
      vim.ui.select = function(items, opts, cb)
        for _, it in ipairs(items) do
          offered[#offered + 1] = opts.format_item(it)
        end
        for _, it in ipairs(items) do
          if opts.format_item(it):find("f3", 1, true) then
            return cb(it)
          end
        end
        error("f3 not offered: " .. table.concat(offered, " | "))
      end
      H.write(dir, "scratch.txt", "edited while moving\n")
      H.keys("m")
      H.settle()
      vim.ui.select, require("rift.ops").confirm = real_select, real_confirm
      H.contains(table.concat(offered, "\n"), "f3 above")
      H.ok(not asked, "f2 doesn't touch app.lua, so no warning")
      -- The move snapshotted an edit made after the picker opened (which rewrites f2
      -- and f3): it still lands on the one f3, not a stale copy of it.
      H.eq("f3", H.sh(dir, [[jj log --no-graph -r 'description(exact:"f3
")' -T 'description.first_line() ++ "
"' 2>/dev/null]]))
      H.eq("scratch.txt", H.sh(dir, [[jj diff --name-only -r 'description(exact:"f1
")' 2>/dev/null]]), "f1 keeps only the new edit")
      H.contains(H.sh(dir, [[jj diff --name-only -r 'description(exact:"f3
")' 2>/dev/null]]), "src/app.lua")
      H.eq("local M = {}\nfunction M.run()\n  return 2\nend\nreturn M", H.sh(dir, [[jj file show -r 'description(exact:"f3
")' src/app.lua 2>/dev/null]]))
    end,
  },
  {
    "jj: m moves a file into an older change on the branch",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      local v = H.status(dir)
      H.goto_row(v, "util.lua")
      local real = vim.ui.select
      vim.ui.select = function(items, opts, cb)
        for _, it in ipairs(items) do
          if opts.format_item(it):find("f1", 1, true) then
            return cb(it)
          end
        end
        error("f1 not offered")
      end
      H.keys("m")
      vim.ui.select = real
      H.eq("return { a = 2 }", H.sh(dir, "jj file show -r 'description(exact:\"f1\n\")' src/util.lua 2>/dev/null"))
      H.eq({ "parent A src/new.lua", "wc A notes.txt" }, sections(v))
    end,
  },
  {
    "jj: m moves selected lines up into a change above @, and @ keeps only the rest",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      H.write(dir, "list.txt", long())
      H.sh(dir, "jj commit -m list 2>/dev/null")
      H.write(dir, "list.txt", long({ [3] = "three", [25] = "twenty-five" }))
      H.sh(dir, "jj commit -m mid 2>/dev/null")
      H.write(dir, "top.txt", "top\n")
      H.sh(dir, "jj describe -m top 2>/dev/null && jj edit @- 2>/dev/null")
      local v = H.status(dir)
      open_right(v, "list.txt", 3)
      local real = vim.ui.select
      vim.ui.select = function(items, opts, cb)
        for _, it in ipairs(items) do
          if opts.format_item(it):find("top", 1, true) then
            return cb(it)
          end
        end
        error("top not offered")
      end
      H.keys("Vm")
      H.settle()
      vim.ui.select = real
      H.eq("mid", H.sh(dir, "jj log --no-graph -r @ -T description 2>/dev/null"))
      H.eq(long({ [25] = "twenty-five" }), H.sh(dir, "jj file show -r @ list.txt 2>/dev/null") .. "\n")
      H.eq(long({ [25] = "twenty-five" }), H.read(dir, "list.txt"))
      H.eq(long({ [3] = "three", [25] = "twenty-five" }), H.sh(dir, "jj file show -r 'description(exact:\"top\n\")' list.txt 2>/dev/null") .. "\n")
    end,
  },
  {
    "jj: m moving @'s last file up keeps @ (empty, with its description)",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      H.write(dir, "list.txt", long())
      H.sh(dir, "jj commit -m list 2>/dev/null")
      H.write(dir, "list.txt", long({ [3] = "three" }))
      H.sh(dir, "jj commit -m mid 2>/dev/null")
      H.write(dir, "top.txt", "top\n")
      H.sh(dir, "jj describe -m top 2>/dev/null && jj edit @- 2>/dev/null")
      local mid = H.sh(dir, "jj log --no-graph -r @ -T change_id 2>/dev/null")
      local v = H.status(dir)
      H.goto_row(v, "list.txt")
      local real = vim.ui.select
      vim.ui.select = function(items, opts, cb)
        for _, it in ipairs(items) do
          if opts.format_item(it):find("top", 1, true) then
            return cb(it)
          end
        end
        error("top not offered")
      end
      H.keys("m")
      H.settle()
      vim.ui.select = real
      H.eq(mid, H.sh(dir, "jj log --no-graph -r @ -T change_id 2>/dev/null"), "@ is still mid")
      H.eq("mid", H.sh(dir, "jj log --no-graph -r @ -T description 2>/dev/null"))
      H.eq("", H.sh(dir, "jj diff --name-only -r @ 2>/dev/null"))
      H.eq(long({ [3] = "three" }), H.sh(dir, "jj file show -r 'description(exact:\"top\n\")' list.txt 2>/dev/null") .. "\n")
    end,
  },
  {
    "jj: x restores a file after asking, u undoes it, d describes @",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      local v = H.status(dir)
      H.goto_row(v, "util.lua")
      H.answer(true, function()
        H.keys("x")
      end)
      H.eq("return { a = 1 }\n", H.read(dir, "src/util.lua"))
      H.keys("u")
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
      H.keys("d")
      local ed = require("rift.editor").current
      H.eq("jjdescription", vim.bo[ed.buf].filetype)
      api.nvim_buf_set_lines(ed.buf, 0, 1, false, { "Tidy util" })
      H.keys("<Esc><C-s>")
      H.eq("Tidy util", H.sh(dir, "jj log --no-graph -r @ -T description 2>/dev/null"))
      H.keys("c")
      ed = require("rift.editor").current
      H.eq("Tidy util", api.nvim_buf_get_lines(ed.buf, 0, 1, false)[1])
      H.keys("<C-s>")
      H.eq("Tidy util", H.sh(dir, "jj log --no-graph -r @- -T description 2>/dev/null"))
      H.eq({ "parent A notes.txt", "parent M src/util.lua" }, sections(v))
    end,
  },
  {
    "jj: the status loads @, @- and their files with one jj call",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      vim.cmd("cd " .. vim.fn.fnameescape(dir))
      local calls = jj_calls(function()
        vim.cmd("Rift")
      end)
      local v = H.view()
      H.eq({ "parent A src/new.lua", "wc A notes.txt", "wc M src/util.lua" }, sections(v))
      local loads = vim.tbl_filter(function(c)
        return not c:match("^file show")
      end, calls)
      H.eq(1, #loads, "jj calls: " .. table.concat(calls, " | "))
      -- Line counts come from the same call.
      for _, f in ipairs(v.files) do
        if f.path == "src/util.lua" then
          H.eq(1, f.added)
          H.eq(1, f.removed)
        end
      end
    end,
  },
  {
    "jj: a merge @ lists its files against its first parent",
    function()
      if vim.fn.executable("jj") == 0 then
        return
      end
      local dir = H.jj_repo()
      H.sh(dir, "jj commit -m wip 2>/dev/null")
      -- @ becomes a merge of the feature work and main.
      H.sh(dir, "jj new @- main 2>/dev/null")
      H.write(dir, "merge.txt", "m\n")
      local v = H.status(dir)
      local wc = {}
      for _, f in ipairs(v.files) do
        if f.section == "wc" then
          wc[#wc + 1] = f.status .. " " .. f.path
        end
      end
      table.sort(wc)
      -- Against the first parent (the feature work), main's README change shows too.
      H.eq({ "A merge.txt", "M README.md" }, wc)
    end,
  },
}