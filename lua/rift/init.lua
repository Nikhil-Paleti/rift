-- rift: a diff viewer for git and jj.
local config = require("rift.config")
local util = require("rift.util")

local M = {}

local did_setup = false

function M.setup(opts)
  config.setup(opts)
  require("rift.highlights").setup()
  did_setup = true
end

local function ensure_setup()
  if not did_setup then
    M.setup({})
  end
end

local function detect(opts)
  if opts and opts.adapter then
    return opts.adapter
  end
  local name = vim.api.nvim_buf_get_name(0)
  local start = (name ~= "" and not name:match("^%a+://")) and vim.fs.dirname(vim.fs.normalize(name)) or vim.fn.getcwd()
  local a, err = require("rift.vcs").detect(start)
  if not a and start ~= vim.fn.getcwd() then
    a, err = require("rift.vcs").detect(vim.fn.getcwd())
  end
  if not a then
    util.warn(err or "not inside a git or jj repository")
  end
  return a
end

M._detect = function(opts)
  ensure_setup()
  return detect(opts)
end

local function new_view(opts)
  ensure_setup()
  local a = detect(opts)
  if not a then
    return nil
  end
  local View = require("rift.view")
  local view = View.new(a)
  view:create_layout()
  return view
end

--- Open rift. `what` is a spec table or a string like "main...", "HEAD~3..HEAD".
---@param what? string|table
---@param opts? { adapter?: table, path?: string }
---@return table? view
function M.open(what, opts)
  if what == nil or what == "" then
    return M.status(opts)
  end
  local spec = type(what) == "table" and what or require("rift.spec").parse(what or "")
  local view = new_view(opts)
  if view then
    view:load(spec, { path = opts and opts.path })
  end
  return view
end

--- The status view: your changes in sections, with staging (git) or squash
--- and split (jj), and the commit editor. Reuses the rift view in this tab.
---@param opts? { adapter?: table }
function M.status(opts)
  ensure_setup()
  local view = require("rift.view").get()
  if view and not (opts and opts.adapter) then
    require("rift.status").load(view)
    return view
  end
  return require("rift.status").open(opts)
end

--- Open one commit out of a log list, ready to step with ]r / [r.
---@param opts? { adapter?: table, path?: string }
function M.open_commit(commits, index, opts)
  local view = new_view(opts)
  if view then
    view:load_commit_in(commits, index, opts and opts.path)
  end
  return view
end

--- The commit graph of this branch, from its merge base with trunk.
---@param opts? { adapter?: table, revs?: string }
function M.log(opts)
  ensure_setup()
  return require("rift.log").open(opts)
end

--- Branches and remotes: checkout, new, rename, delete, track, push, fetch, pull.
---@param opts? { adapter?: table }
function M.branches(opts)
  ensure_setup()
  local a = detect(opts)
  return a and require("rift.screen").go("branches", a)
end

--- Stashes (git) or the operation log (jj).
---@param opts? { adapter?: table }
function M.stash(opts)
  ensure_setup()
  local a = detect(opts)
  return a and require("rift.screen").go("shelf", a)
end

--- History of one file (repo-relative or absolute path; defaults to the current buffer).
function M.history(path, opts)
  ensure_setup()
  local a = detect(opts)
  if not a then
    return
  end
  if not path or path == "" then
    local name = vim.api.nvim_buf_get_name(0)
    if name == "" or name:match("^%a+://") then
      local v = require("rift.view").get()
      path = v and v:current_path()
      if not path then
        return util.warn("no file to show history for")
      end
    else
      path = name
    end
  end
  if path:sub(1, 1) == "/" or path:match("^%a:[/\\]") then
    path = util.relpath(a.root, vim.fs.normalize(path)) or path
  end
  local view = require("rift.view").get()
  if not view then
    view = new_view({ adapter = a })
  end
  if view then
    view:load_history(path)
  end
  return view
end

--- Review a GitHub PR: number (or "#12") opens it, a list name (mine, closed,
--- review, all) lists those PRs to pick from, nothing lists your open ones.
--- Talks to GitHub through `gh`, on the repo's own host.
---@param number? integer|string
---@param opts? { adapter?: table }
function M.pr(number, opts)
  ensure_setup()
  return require("rift.pr").open(number, opts)
end

--- GitHub issues: number (or "#12") opens it, a list name (mine, closed,
--- assigned, all, all-closed) lists those, nothing lists your open issues
--- (Tab for the other lists, C-s to search GitHub).
---@param number? integer|string
---@param opts? { adapter?: table }
function M.issues(number, opts)
  ensure_setup()
  return require("rift.issues").open(number, opts)
end

--- The revision picker. Reuses the rift view in this tab, if any.
function M.pick(opts)
  ensure_setup()
  require("rift.picker").open(require("rift.view").get(), opts)
end

function M.close()
  local v = require("rift.view").get() or require("rift.log").get() or require("rift.screen").get()
  if v then
    v:close()
  end
end

--- Close rift if it's open in this tab, otherwise open it.
function M.toggle(what)
  local v = require("rift.view").get()
  if v then
    return v:close()
  end
  return M.open(what)
end

--- Run a named action (see `:h rift-actions`) in the current rift view.
function M.action(name)
  require("rift.actions").run(name)
end

--- Command-line completion: branches, bookmarks, tags and common revisions.
function M.complete(arglead)
  local ok, a = pcall(require("rift.vcs").detect, vim.fn.getcwd())
  if not ok or not a then
    return {}
  end
  local prefix, lead = arglead:match("^(.-%.%.%.?)(.*)$")
  if not prefix then
    prefix, lead = "", arglead
  end
  local out = {}
  for _, c in ipairs(a:complete() or {}) do
    if vim.startswith(c, lead) then
      out[#out + 1] = prefix .. c
    end
  end
  return out
end

return M
