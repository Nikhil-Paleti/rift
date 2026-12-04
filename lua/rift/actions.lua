-- Named actions, used by keymaps and `require("rift").action(name)`.
local util = require("rift.util")

local M = {}

local function view()
  return require("rift.view").get()
end

--- Your own adapter (jj in a jj repo), also while a PR is showing.
local function home(v)
  return require("rift.pr").home(v)
end

local function leave_pr(v)
  require("rift.pr").leave(v)
end

M.list = {
  select = { "open file / fold folder", function(v) v:select() end },
  output = { "show or hide what rift ran", function(v) require("rift.drawer").toggle(home(v).root) end },
  collapse = { "fold folder", function(v) v:collapse() end },
  collapse_all = { "fold all", function(v) v:set_all_collapsed(true) end },
  expand_all = { "unfold all", function(v) v:set_all_collapsed(false) end },
  next_file = { "next file", function(v) v:next_file(1) end },
  prev_file = { "previous file", function(v) v:next_file(-1) end },
  next_commit = { "step to newer commit", function(v) v:step(1) end },
  prev_commit = { "step to older commit", function(v) v:step(-1) end },
  back = { "back to the whole range", function(v) v:back() end },
  pick = {
    "pick what to compare",
    function(v)
      leave_pr(v)
      require("rift.picker").open(v)
    end,
  },
  toggle_merge_base = { "merge base ⇄ direct diff", function(v) v:toggle_merge_base() end },
  toggle_tree = { "tree or flat list", function(v) v:toggle_tree() end },
  history = {
    "history of this file",
    function(v)
      local path = v:current_path()
      if path then
        v:load_history(path)
      end
    end,
  },
  open_commit = { "open whole commit", function(v) v:open_commit() end },
  widen = { "file history: all ⇄ this branch", function(v) v:widen() end },
  log = { "commit graph of this branch", function(v) require("rift.screen").go("log", home(v)) end },
  branches = { "branches and remotes", function(v) require("rift.screen").go("branches", home(v)) end },
  shelf = { util.shelf_name, function(v) require("rift.screen").go("shelf", home(v)) end },
  status = {
    "status: stage, squash, commit",
    function(v)
      leave_pr(v)
      require("rift.status").load(v)
    end,
  },
  refresh = {
    "refresh",
    function(v)
      if require("rift.pr").state(v) then
        return require("rift.pr").refresh(v)
      end
      v:refresh()
    end,
  },
  goto_file = { "edit file in your last tab", function(v) v:goto_file() end },
  copy_path = { "copy path", function(v) v:copy_path() end },
  focus_panel = { "focus the panel", function(v) v:focus_panel() end },
  toggle_panel = { "show / hide panel", function(v) v:toggle_panel() end },
  close = {
    "close rift",
    function(v)
      local pr = require("rift.pr").state(v)
      if pr and #pr.pending > 0 then
        local n = #pr.pending
        if not require("rift.ops").confirm(("Close and drop %d pending review comment%s?"):format(n, n == 1 and "" or "s")) then
          return
        end
      end
      v:close()
    end,
  },
  help = {
    "this help",
    function(v)
      if v.mode == "status" then
        return require("rift.status").help(v)
      end
      if require("rift.pr").state(v) then
        return require("rift.pr").help(v)
      end
      require("rift.help").open(v, { title = v.mode == "history" and "file history" or "diff" })
    end,
  },
}

function M.run(name)
  local v = view()
  local a = M.list[name]
  if not a then
    return util.warn("unknown action " .. tostring(name))
  end
  if not v then
    return util.warn("not in a rift view")
  end
  a[2](v)
end

function M.describe(name)
  local a = M.list[name]
  return a and a[1] or name
end

return M
