local H = require("tests.helpers")
local util = require("rift.util")
local spec = require("rift.spec")
local Git = require("rift.vcs.git")
local Jj = require("rift.vcs.jj")

return {
  {
    "spec.parse understands the revision forms",
    function()
      H.eq({ kind = "working" }, spec.parse(""))
      H.eq({ kind = "range", left = "main", merge_base = false }, spec.parse("main"))
      H.eq({ kind = "range", left = "main", right = "HEAD", merge_base = false }, spec.parse("main..HEAD"))
      H.eq({ kind = "range", left = "main", merge_base = true }, spec.parse("main..."))
      H.eq({ kind = "range", left = "HEAD", right = "feat", merge_base = false }, spec.parse("..feat"))
      H.eq({ kind = "range", left = "origin/main", right = "HEAD", merge_base = true }, spec.parse("origin/main...HEAD"))
      H.eq({ kind = "range", left = "a", right = "b", merge_base = false }, spec.parse("a b"))
      H.eq({ kind = "range", left = "HEAD~3", merge_base = false }, spec.parse({ "HEAD~3" }))
    end,
  },
  {
    "spec.parse leaves jj revsets with dots in strings and parens alone",
    function()
      H.eq({ kind = "range", left = "trunk()", right = "@", merge_base = false }, spec.parse("trunk()..@"))
      H.eq(
        { kind = "range", left = 'description("a..b")', merge_base = false },
        spec.parse('description("a..b")')
      )
      H.eq(
        { kind = "range", left = "fork_point(a | b)", right = "@", merge_base = true },
        spec.parse("fork_point(a | b)...@")
      )
    end,
  },
  {
    "git name-status parser handles renames and odd paths",
    function()
      local out = table.concat({ "M", "a b.txt", "R087", "old.lua", "new.lua", "D", "gone", "A", "dir/ü.md", "" }, "\0")
      H.eq({
        { status = "M", path = "a b.txt" },
        { status = "R", old_path = "old.lua", path = "new.lua" },
        { status = "D", path = "gone" },
        { status = "A", path = "dir/ü.md" },
      }, Git._parse_name_status(out))
    end,
  },
  {
    "git numstat parser handles binaries and renames",
    function()
      local out = table.concat({ "3\t1\ta.txt", "-\t-\timg.png", "2\t0\t", "old.lua", "new.lua", "" }, "\0")
      local s = Git._parse_numstat(out)
      H.eq({ added = 3, removed = 1 }, { added = s["a.txt"].added, removed = s["a.txt"].removed })
      H.ok(s["img.png"].binary, "binary flagged")
      H.eq(2, s["new.lua"].added)
    end,
  },
  {
    "jj summary parser splits renames",
    function()
      local out = "M src/a.lua\nA new.txt\nD old.txt\nR docs/{guide.md => manual.md}\nR {a => b}/x.lua\nC src/{x.lua => y.lua}\n"
      H.eq({
        { status = "M", path = "src/a.lua" },
        { status = "A", path = "new.txt" },
        { status = "D", path = "old.txt" },
        { status = "R", old_path = "docs/guide.md", path = "docs/manual.md" },
        { status = "R", old_path = "a/x.lua", path = "b/x.lua" },
        { status = "C", old_path = "src/x.lua", path = "src/y.lua" },
      }, Jj._parse_summary(out))
    end,
  },
  {
    "jj git-diff stats parser counts lines",
    function()
      local out = table.concat({
        "diff --git a/src/a.lua b/src/a.lua",
        "index 111..222 100644",
        "--- a/src/a.lua",
        "+++ b/src/a.lua",
        "@@ -1,1 +1,2 @@",
        "-old",
        "+new",
        "+more",
        "diff --git a/img.png b/img.png",
        "Binary files a/img.png and b/img.png differ",
        "",
      }, "\n")
      local s = Jj._parse_stats(out)
      H.eq(2, s["src/a.lua"].added)
      H.eq(1, s["src/a.lua"].removed)
      H.ok(s["img.png"].binary, "binary flagged")
    end,
  },
  {
    "panel tree compacts single-child folders",
    function()
      local panel = require("rift.panel")
      local root = panel.build_tree({
        { status = "M", path = "lua/rift/view.lua" },
        { status = "M", path = "lua/rift/vcs/git.lua" },
        { status = "A", path = "README.md" },
      }, true)
      local names = {}
      for _, d in ipairs(root.dir_list) do
        names[#names + 1] = d.name
      end
      H.eq({ "lua/rift" }, names)
    end,
  },
  {
    "hunks: a changed block moves whole, a pure block line by line",
    function()
      local hunks = require("rift.hunks")
      local from = { "a", "b", "c", "d", "e" }
      local to = { "a", "B", "c", "d", "x", "y", "e" }
      -- Selecting inside the changed line takes that hunk only.
      H.eq({ "a", "B", "c", "d", "e" }, (hunks.move(from, to, "to", 2, 2)))
      -- Selecting one of two added lines takes just that line.
      H.eq({ "a", "b", "c", "d", "y", "e" }, (hunks.move(from, to, "to", 6, 6)))
      -- A selection over both hunks takes both.
      local new, n = hunks.move(from, to, "to", 1, 7)
      H.eq(to, new)
      H.eq(2, n)
      -- Selected deleted lines go; the rest stay.
      H.eq({ "a", "c", "d", "e" }, (hunks.move({ "a", "b", "c", "d", "e" }, { "a", "e" }, "from", 2, 2)))
      -- Nothing selected that changed.
      H.eq(nil, (hunks.move(from, to, "to", 4, 4)))
    end,
  },
  {
    "util.sort sorts like table.sort, keeps equal rows in order, and yields in a coroutine",
    function()
      local util = require("rift.util")
      math.randomseed(3)
      for _, n in ipairs({ 0, 1, 2, 3, 7, 100, 4097, 30001 }) do
        local list, want = {}, {}
        for i = 1, n do
          list[i] = { k = math.random(1, 50), i = i }
          want[i] = list[i]
        end
        table.sort(want, function(x, y)
          return x.k < y.k or (x.k == y.k and x.i < y.i)
        end)
        local got
        local done = false
        util.spawn(function()
          got = util.sort(list, function(x, y)
            return x.k < y.k
          end)
          done = true
        end)
        vim.wait(5000, function()
          return done
        end)
        H.eq(true, got == list)
        H.eq(want, list)
      end
    end,
  },
  {
    "system_split returns the part before the marker first, then the whole output",
    function()
      local util = require("rift.util")
      local cases = {
        -- A first part bigger than a pipe chunk, so the marker arrives in a later one.
        { cmd = "head -c 300000 /dev/zero | tr '\\0' a; printf '\\nMARK 1\\nrest\\n'", head = 300001, early = true, code = 0 },
        { cmd = "printf 'MARK first\\nx\\n'", head = 0, early = true, code = 0 },
        { cmd = "printf 'no marker\\n'", head = 10, early = false, code = 0 },
        { cmd = "printf 'x MARK\\n'; exit 3", head = 7, early = false, code = 3 },
        { cmd = "", head = 0, early = false, code = 0 },
        -- The marker text in the middle of a line never counts, even when a later
        -- chunk is searched from inside the earlier one.
        { cmd = "printf 'M xMARK a'; sleep 0.3; printf '\\nreal\\nMARK b\\n'", head = 15, early = true, code = 0 },
        { cmd = "printf 'M x\\n'; sleep 0.3; printf 'MARK b\\n'", head = 4, early = true, code = 0 },
        { cmd = "printf 'M x\\nMA'; sleep 0.3; printf 'RK b\\n'", head = 4, early = true, code = 0 },
      }
      for _, c in ipairs(cases) do
        local got
        local done = false
        util.spawn(function()
          local head, finish, early = util.system_split({ "sh", "-c", c.cmd }, {}, "MARK")
          local res = finish()
          got = { #head, early, res.code, res.stdout:sub(1, #head) == head }
          done = true
        end)
        vim.wait(10000, function()
          return done
        end)
        H.eq({ c.head, c.early, c.code, true }, got, c.cmd)
      end
    end,
  },
  {
    "cmdlog records every command with its result, never its output",
    function()
      local cmdlog = require("rift.cmdlog")
      local dir = H.tmpdir("cmdlog")
      local seen = {}
      local stop = cmdlog.subscribe(function(root, e)
        seen[#seen + 1] = { root, e.running }
      end)
      local res = util.system(
        { "sh", "-c", "printf 'a\\nb\\nc'; for i in 1 2 3 4 5; do echo err$i >&2; done; exit 3" },
        { cwd = dir, env = { GH_TOKEN = "s3cret", GIT_CONFIG_KEY_0 = "remote.origin.tagOpt" } }
      )
      stop()
      H.eq(3, res.code)
      local list = cmdlog.list(dir)
      H.eq(1, #list)
      local e = list[1]
      H.eq({ false, 3, 3, 5 }, { e.running, e.code, e.out_lines, e.out_bytes })
      H.eq("err1\nerr2\nerr3\nerr4\nerr5", e.stderr)
      H.eq(nil, e.stdout)
      H.eq({ GH_TOKEN = "…", GIT_CONFIG_KEY_0 = "remote.origin.tagOpt" }, e.env)
      H.eq(true, e.secs >= 0)
      H.eq({ { dir, true }, { dir, false } }, seen)
    end,
  },
  {
    "cmdlog keeps the end of stderr, a fixed number of entries, and groups by coroutine",
    function()
      local cmdlog = require("rift.cmdlog")
      local dir = H.tmpdir("cmdlog")
      local res = util.system({ "sh", "-c", "for i in $(seq 1 30); do echo line$i >&2; done" }, { cwd = dir })
      H.eq(0, res.code)
      local lines = vim.split(cmdlog.list(dir)[1].stderr, "\n")
      H.eq({ cmdlog.TAIL_LINES, "line11", "line30" }, { #lines, lines[1], lines[#lines] })

      local max = cmdlog.MAX
      cmdlog.MAX = 3
      for i = 1, 5 do
        util.system({ "sh", "-c", "exit " .. i }, { cwd = dir })
      end
      cmdlog.MAX = max
      local codes = vim.tbl_map(function(e)
        return e.code
      end, cmdlog.list(dir))
      H.eq({ 3, 4, 5 }, codes)

      cmdlog.clear(dir)
      for _ = 1, 2 do
        util.spawn(function()
          util.system({ "true" }, { cwd = dir })
          util.system({ "true" }, { cwd = dir })
        end)
      end
      H.settle()
      local g = vim.tbl_map(function(e)
        return e.group
      end, cmdlog.list(dir))
      local per = {}
      for _, id in ipairs(g) do
        per[id] = (per[id] or 0) + 1
      end
      H.eq({ 2, 2 }, vim.tbl_values(per))
    end,
  },
  {
    "cmdlog files a command under the repository it was pointed at",
    function()
      local cmdlog = require("rift.cmdlog")
      H.eq("/r", cmdlog.root_of({ "git", "-C", "/r", "status" }, "/elsewhere"))
      H.eq("/r", cmdlog.root_of({ "jj", "-R", "/r/", "log" }))
      H.eq("/r", cmdlog.root_of({ "git", "--git-dir", "/r/.git", "cat-file" }))
      H.eq("/r", cmdlog.root_of({ "git", "--git-dir", "/r/.jj/repo/store/git", "cat-file" }))
      H.eq("/r", cmdlog.root_of({ "git", "-C", "/r", "commit", "-C", "HEAD" }))
      H.eq("/w", cmdlog.root_of({ "gh", "pr", "view", "-R", "acme/mono" }, "/w"))
      H.eq("/w", cmdlog.root_of({ "gh", "api" }, "/w"))
      H.eq("", cmdlog.root_of({ "gh", "api" }))
    end,
  },
  {
    "drawer: the short form leaves out rift's own flags and cuts long arguments",
    function()
      local drawer = require("rift.drawer")
      H.eq("git log -6 main", drawer.short({ "git", "-C", "/r", "--no-pager", "-c", "core.quotepath=false", "-c", "color.ui=never", "log", "-6", "main" }))
      H.eq("git commit -C HEAD", drawer.short({ "git", "-C", "/r", "commit", "-C", "HEAD" }))
      H.eq("jj log -r @", drawer.short({ "jj", "--no-pager", "--color=never", "-R", "/r", "log", "-r", "@" }))
      H.eq("gh api graphql -f 'query=query {…'", drawer.short({ "gh", "api", "graphql", "-f", "query=query {\n  repository { id }\n}" }))
      H.eq("jj log", drawer.verb({ "jj", "-R", "/r", "log", "-r", "@" }))
      H.eq("A=1 jj log", drawer.exact({ cmd = { "jj", "log" }, env = { A = "1" } }))
    end,
  },
  {
    "drawer: an action shows once with its command, other commands fold by the coroutine that ran them",
    function()
      local drawer = require("rift.drawer")
      local output = require("rift.output")
      local dir = H.tmpdir("drawer")
      local a = {
        root = dir,
        kind = "git",
        cmd = function(_, argv)
          return vim.list_extend({ "git", "-C", dir }, argv)
        end,
      }
      util.spawn(function()
        output.run(a, "say version", { "--version" }, { quiet = true })
      end)
      util.spawn(function()
        util.system({ "true" }, { cwd = dir })
        util.system({ "sh", "-c", "exit 2" }, { cwd = dir })
      end)
      util.spawn(function()
        util.system({ "echo", "one" }, { cwd = dir })
      end)
      H.settle()
      local lines = drawer.render(dir)
      local text = table.concat(lines, "\n")
      H.contains(text, "✓ say version · ")
      H.contains(text, "$ git --version")
      H.ok(not text:find("$ git -C", 1, true), "the action's own command shows once, as the action:\n" .. text)
      H.contains(text, "▸ 2 commands · true, sh -c · 1 failed")
      H.contains(text, "✓ $ echo one · ")
      H.not_contains(text, "$ true")

      -- <Tab> opens a group, a shows actions only.
      local _, _, map = drawer.render(dir)
      local at
      for lnum, row in pairs(map) do
        if row.kind == "group" then
          at = lnum
        end
      end
      local buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      local win = vim.api.nvim_open_win(buf, true, { relative = "editor", row = 0, col = 0, width = 80, height = 10 })
      vim.api.nvim_win_set_cursor(win, { at, 0 })
      local keys = drawer.keys(function()
        return dir
      end, function()
        return win
      end, function()
        return map
      end, function() end)
      keys["<Tab>"]()
      text = table.concat((drawer.render(dir)), "\n")
      H.contains(text, "▾ 2 commands")
      H.contains(text, "✓ $ true · ")
      H.contains(text, "✗ $ sh -c 'exit 2' · ")
      keys.a()
      text = table.concat((drawer.render(dir)), "\n")
      H.contains(text, "say version")
      H.not_contains(text, "commands ·")
      H.not_contains(text, "echo one")
      keys.a()
      vim.api.nvim_win_close(win, true)
    end,
  },
}
