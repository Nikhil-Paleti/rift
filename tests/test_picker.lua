local H = require("tests.helpers")
local api = vim.api

-- Answer vim.ui.select / vim.ui.input calls from a queue of choosers.
local function stub_ui(answers)
  local seen = {}
  local orig_select, orig_input = vim.ui.select, vim.ui.input
  vim.ui.select = function(items, opts, on_choice)
    local labels = vim.tbl_map(function(it)
      return opts.format_item(it)
    end, items)
    seen[#seen + 1] = { prompt = opts.prompt, labels = labels }
    local pick = table.remove(answers, 1)
    for i, l in ipairs(labels) do
      if l:find(pick, 1, true) then
        return on_choice(items[i], i)
      end
    end
    error("no item matching " .. pick .. " in " .. vim.inspect(labels))
  end
  vim.ui.input = function(_, on_confirm)
    on_confirm(table.remove(answers, 1))
  end
  return seen, function()
    vim.ui.select, vim.ui.input = orig_select, orig_input
  end
end

local function run(dir, answers, fn)
  vim.cmd("cd " .. dir)
  local seen, restore = stub_ui(answers)
  local ok, err = pcall(function()
    fn(seen)
  end)
  restore()
  assert(ok, err)
end

return {
  {
    "the presets for a git branch with an upstream",
    function()
      run(H.git_repo(), { "Branch vs trunk" }, function(seen)
        vim.cmd("RiftPick")
        H.settle()
        local labels = table.concat(seen[1].labels, "\n")
        for _, want in ipairs({
          "Working copy changes",
          "Branch vs remote",
          "Branch vs trunk",
          "Compare with branch",
          "One commit",
          "Commit range",
          "Type a revision",
        }) do
          H.contains(labels, want)
        end
        H.contains(labels, "origin/feature")
        local v = H.view()
        H.eq("range", v.spec.kind)
        H.eq("origin/main", v.spec.left)
        H.eq(true, v.spec.merge_base)
        H.eq(5, #v.files)
      end)
    end,
  },
  {
    "pick a branch, then a single commit from inside the view",
    function()
      -- " f2 " with spaces: a bare "f2" can also match a commit's short hash.
      run(H.git_repo(), { "Compare with branch", "main", "One commit", " f2 " }, function(seen)
        local v = H.open(vim.fn.getcwd())
        api.nvim_set_current_win(v.wins.panel)
        H.keys("p")
        H.eq("main", v.spec.left, vim.inspect(seen))
        H.keys("p")
        H.eq("commit", v.spec.kind)
        H.eq("f2", v.spec.subject)
        H.keys("]r")
        H.eq("f3", v.spec.subject, "]r steps on from the picked commit")
      end)
    end,
  },
  {
    "a commit range spans oldest to newest",
    function()
      run(H.git_repo(), { "Commit range", " f1 ", " f2 " }, function(seen)
        vim.cmd("RiftPick")
        H.settle()
        H.contains(seen[2].prompt, "oldest")
        H.contains(seen[3].prompt, "newest")
        H.contains(seen[3].labels, "f3")
        H.not_contains(seen[3].labels, "init", "only commits at or after the oldest are offered")
        local v = H.view()
        H.eq({ "M src/app.lua", "R docs/manual.md <- docs/guide.md" }, H.paths(v))
      end)
    end,
  },
  {
    "typing a revision",
    function()
      run(H.git_repo(), { "Type a revision", "HEAD~1..HEAD" }, function()
        vim.cmd("RiftPick")
        H.settle()
        H.eq({ "A src/new.lua" }, H.paths(H.view()))
      end)
    end,
  },
  {
    "file history from the picker uses the current file",
    function()
      local dir = H.git_repo()
      run(dir, { "File history" }, function(seen)
        vim.cmd("edit src/app.lua")
        vim.cmd("RiftPick")
        H.settle()
        H.contains(seen[1].labels, "src/app.lua")
        local v = H.view()
        H.eq("history", v.mode)
        H.eq("src/app.lua", v.history.path)
      end)
    end,
  },
  {
    "jj presets name bookmarks and revsets",
    function()
      if vim.fn.executable("jj") ~= 1 then
        return
      end
      run(H.jj_repo(), { "Compare with bookmark", "main" }, function(seen)
        vim.cmd("RiftPick")
        H.settle()
        local labels = table.concat(seen[1].labels, "\n")
        H.contains(labels, "Compare with bookmark")
        H.contains(labels, "trunk()..@")
        H.contains(labels, "Branch vs trunk main")
        local v = H.view()
        H.eq("jj", v.adapter.kind)
        H.eq("main", v.spec.left)
        H.eq(5, #v.files)
      end)
    end,
  },
  {
    "uses the snacks picker when it is installed",
    function()
      local captured
      _G.Snacks = {
        picker = {
          pick = function(opts)
            captured = opts
          end,
        },
      }
      local ok, err = pcall(function()
        vim.cmd("cd " .. H.git_repo())
        vim.cmd("RiftPick")
        H.settle()
        H.ok(captured, "snacks picker opened")
        H.eq("Rift: compare", captured.title)
        local first = captured.items[1]
        H.eq("Working copy changes", first.text)
        H.ok(type(captured.format(first)) == "table", "items are formatted as chunks")
        captured.confirm({ close = function() end }, first)
        vim.wait(50)
        H.settle()
        H.eq("working", H.view().spec.kind)
      end)
      _G.Snacks = nil
      assert(ok, err)
    end,
  },
}
