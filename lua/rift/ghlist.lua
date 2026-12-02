-- A list of GitHub items (PRs, issues) to pick from: a few views that are each
-- one GitHub search, <Tab> / <S-Tab> between them and <C-s> to search GitHub
-- for what's typed. Each list is one capped search, so it's as quick in a
-- monorepo as in a small repo.
--
-- A source says what's listed:
--   noun     "PRs"                          used in the rows and prompts
--   title    "Pull requests"                the picker's title
--   views    { { name, arg, q, empty, mine? } }  the searches; `arg` names one for
--                                          :RiftPR / :RiftIssues; `mine` leaves authors out
--   search   fun(q): items?, total|err      one GitHub search (runs in a coroutine)
--   item     fun(x, show_author): item      a row for the picker
--   open     fun(number)                    what picking an item (or typing #n) does
local util = require("rift.util")

local M = {}

--- What an argument to :RiftPR / :RiftIssues asks for: a number ("12" or "#12"), or the
--- index of the view named `arg`. Nothing for nothing; an error for anything else.
---@return integer? number, integer? index, string? err
function M.parse(views, arg)
  arg = arg and vim.trim(tostring(arg)) or ""
  if arg == "" then
    return nil, nil
  end
  local number = arg:match("^#?(%d+)$")
  if number then
    return tonumber(number), nil
  end
  local names = {}
  for i, view in ipairs(views) do
    if view.arg == arg then
      return nil, i
    end
    names[#names + 1] = view.arg
  end
  return nil, nil, ("%s is not a number or a list (%s)"):format(arg, table.concat(names, ", "))
end

--- Completion for :RiftPR / :RiftIssues: the view names.
function M.complete(views, lead)
  local ret = {}
  for _, view in ipairs(views) do
    if view.arg:find(lead, 1, true) == 1 then
      ret[#ret + 1] = view.arg
    end
  end
  return ret
end

--- "Pull requests · acme/mono   [Mine open]  Mine closed  …"
local function tabs_title(src, slug, current)
  local parts = {}
  for i, view in ipairs(src.views) do
    parts[#parts + 1] = i == current and ("[" .. view.name .. "]") or view.name
  end
  return ("%s · %s   %s"):format(src.title, slug, table.concat(parts, "  "))
end

--- Show `src` on view `index` (default: the first), or the results of GitHub
--- search `query` when it's given. In the snacks picker <Tab> / <S-Tab> switch
--- views and <C-s> searches GitHub for what's typed; vim.ui.select offers the
--- same as rows at the end. Runs in a coroutine.
---@param slug string owner/name, for the title
function M.pick(src, slug, index, query)
  query = query and vim.trim(query) or nil
  if query == "" then
    query = nil
  end
  local number = query and query:match("^#?(%d+)$")
  if number then
    return src.open(tonumber(number))
  end
  index = query and 0 or index or 1
  local view = query and { name = "Search", q = query, empty = ("No %s match %s"):format(src.noun, query) } or src.views[index]
  local list, total = src.search(view.q)
  if not list then
    return util.warn(total)
  end
  local function go(i)
    util.spawn(function()
      M.pick(src, slug, (i - 1) % #src.views + 1)
    end)
  end
  local function search(text)
    local function run(q)
      if q and vim.trim(q) ~= "" then
        util.spawn(function()
          M.pick(src, slug, nil, q)
        end)
      end
    end
    if text and vim.trim(text) ~= "" then
      return run(text)
    end
    vim.ui.input({ prompt = ("Search %s on GitHub: "):format(src.noun), default = query }, run)
  end
  local items = {}
  for _, x in ipairs(list) do
    items[#items + 1] = src.item(x, not view.mine)
  end
  local picker = require("rift.picker")
  local snacks = picker.uses_snacks()
  if #items == 0 then
    items[1] = {
      chunks = { { "  " .. view.empty, "RiftDim" }, { snacks and "  · Tab for the other views" or "", "RiftKey" } },
      preview_lines = { "# " .. view.name, "", view.empty .. "." },
      empty = true,
    }
  elseif total > #list then
    items[#items + 1] = {
      chunks = { { ("  ⋯ %d more · newest %d shown"):format(total - #list, #list), "RiftDim" } },
      preview_lines = { "# " .. view.name, "", ("GitHub has %d; rift shows the %d updated most recently (`pr.limit`)."):format(total, #list) },
      more = true,
    }
  end
  local hint = "Tab next view · S-Tab previous · type to filter · C-s search GitHub for what you typed"
  for _, it in ipairs(items) do
    vim.list_extend(it.preview_lines, { "", "---", hint })
  end
  local others = { { chunks = { { "⌕ ", "RiftKey" }, { ("Search all %s…"):format(src.noun), "RiftFile" } }, search = true } }
  for i, v in ipairs(src.views) do
    if i ~= index then
      others[#others + 1] = { chunks = { { "→ ", "RiftKey" }, { v.name, "RiftFile" } }, view = i }
    end
  end
  local title = query and ("%s · %s   Search: %s   · Tab for your views"):format(src.title, slug, query)
    or tabs_title(src, slug, index)
  picker.select(items, {
    title = title,
    keys = {
      { lhs = "<Tab>", desc = "next view", run = function()
        go(index + 1)
      end },
      { lhs = "<S-Tab>", desc = "previous view", run = function()
        go(query and 0 or index - 1)
      end },
      { lhs = "<C-s>", desc = "search GitHub for what's typed", run = search },
    },
    fallback_items = others,
  }, function(item)
    if item.search then
      return search()
    elseif item.view then
      return go(item.view)
    elseif item.empty then
      return snacks and go(index + 1) or nil
    elseif item.number then
      src.open(item.number)
    end
  end)
end

return M
