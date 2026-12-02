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

--- One list's rows: the items, a row for an empty list or for rows past the cap, and the
--- key hints at the end of every preview.
local function rows(src, view, list, total, snacks)
  local items = {}
  for _, x in ipairs(list) do
    items[#items + 1] = src.item(x, not view.mine)
  end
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
  return items
end

--- The row shown while a list loads.
local function loading(view)
  return {
    {
      chunks = { { "  Loading " .. view.name .. "…", "RiftDim" } },
      preview_lines = { "# " .. view.name, "", "Asking GitHub…" },
      loading = true,
    },
  }
end

--- The view to show: views[index], or a GitHub search for `query`.
local function view_for(src, index, query)
  return query and { name = "Search", q = query, empty = ("No %s match %s"):format(src.noun, query) } or src.views[index]
end

local function title_for(src, slug, index, query)
  return query and ("%s · %s   Search: %s   · Tab for your views"):format(src.title, slug, query)
    or tabs_title(src, slug, index)
end

--- Ask for a GitHub search with vim.ui.input (starting from `default`), then run(text).
local function ask(src, default, run)
  vim.ui.input({ prompt = ("Search %s on GitHub: "):format(src.noun), default = default }, function(q)
    if q and vim.trim(q) ~= "" then
      run(q)
    end
  end)
end

--- Show `src` on view `index` (default: the first), or the results of GitHub
--- search `query` when it's given. In the snacks picker <Tab> / <S-Tab> switch
--- views and <C-s> searches GitHub for what's typed, all in the open picker:
--- each list loads once and is kept while it stays open. vim.ui.select offers the
--- same as rows at the end, and opens again for each. Runs in a coroutine.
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
  local view = view_for(src, index, query)
  local list, total = src.search(view.q)
  if not list then
    return util.warn(total)
  end
  local picker = require("rift.picker")
  local snacks = picker.uses_snacks()
  local items = rows(src, view, list, total, snacks)

  -- What the open picker shows: views[at.index], or the search at.query (at.index 0).
  local at = { index = index, query = query }
  local cache = {} -- rows per view index, and per search text
  local function key(i, q)
    return q and ("search:" .. q) or i
  end
  cache[key(index, query)] = items

  --- Show view `i` or search `q` in the open picker, loading it the first time.
  local function show(h, i, q)
    at.index, at.query = i, q
    local v, k = view_for(src, i, q), key(i, q)
    local title = title_for(src, slug, i, q)
    if cache[k] then
      return h.set(cache[k], title)
    end
    h.set(loading(v), title)
    util.spawn(function()
      local l, t = src.search(v.q)
      if not l then
        util.warn(t)
        -- Not cached: coming back to it tries again.
        if h.open() and at.index == i and at.query == q then
          h.set({ {
            chunks = { { "  Couldn't load " .. v.name .. " · Tab to move on, back here to try again", "RiftDim" } },
            preview_lines = { "# " .. v.name, "", tostring(t) },
            failed = true,
          } }, title)
        end
        return
      end
      cache[k] = rows(src, v, l, t, true)
      -- Only if it's still the list on screen: Tab may have moved on while this loaded.
      if h.open() and at.index == i and at.query == q then
        h.set(cache[k], title)
      end
    end)
  end
  local function step(h, by)
    local from = at.query and (by > 0 and 0 or 1) or at.index
    show(h, (from + by - 1) % #src.views + 1, nil)
  end
  --- C-s: a number opens that item, other text searches GitHub in place, and with
  --- nothing typed it asks for the search.
  local function search(text, h)
    text = vim.trim(text or "")
    local n = text:match("^#?(%d+)$")
    if n then
      h.close()
      return src.open(tonumber(n))
    end
    if text ~= "" then
      -- GitHub matched it (in bodies too); typed text would filter those rows away.
      h.clear()
      return show(h, 0, text)
    end
    h.close()
    vim.schedule(function()
      ask(src, at.query, function(q)
        util.spawn(function()
          M.pick(src, slug, nil, q)
        end)
      end)
    end)
  end

  -- vim.ui.select has no keys: its rows at the end open it again on another view.
  local function go(i)
    util.spawn(function()
      M.pick(src, slug, (i - 1) % #src.views + 1)
    end)
  end
  local others = { { chunks = { { "⌕ ", "RiftKey" }, { ("Search all %s…"):format(src.noun), "RiftFile" } }, search = true } }
  for i, v in ipairs(src.views) do
    if i ~= index then
      others[#others + 1] = { chunks = { { "→ ", "RiftKey" }, { v.name, "RiftFile" } }, view = i }
    end
  end

  picker.select(items, {
    title = title_for(src, slug, index, query),
    keys = {
      { lhs = "<Tab>", desc = "next view", stay = true, run = function(_, h)
        step(h, 1)
      end },
      { lhs = "<S-Tab>", desc = "previous view", stay = true, run = function(_, h)
        step(h, -1)
      end },
      { lhs = "<C-s>", desc = "search GitHub for what's typed", stay = true, run = search },
    },
    fallback_items = others,
  }, function(item)
    if item.search then
      return ask(src, query, function(q)
        util.spawn(function()
          M.pick(src, slug, nil, q)
        end)
      end)
    elseif item.view then
      return go(item.view)
    elseif item.empty then
      -- Enter on an empty list moves on to the next one (snacks: Tab does the same).
      return snacks and go((at.query and 0 or at.index) + 1) or nil
    elseif item.number then
      src.open(item.number)
    end
  end)
end

return M
