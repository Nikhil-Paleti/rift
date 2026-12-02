-- The revision picker: presets, then branch / commit / range sub-pickers.
-- Uses the snacks.nvim picker (with live previews) when it's installed and
-- falls back to vim.ui.select.
local config = require("rift.config")
local util = require("rift.util")

local M = {}

local function has_snacks()
  return type(_G.Snacks) == "table" and _G.Snacks.picker ~= nil and type(_G.Snacks.picker.pick) == "function"
end

local function plain(chunks)
  local out = {}
  for _, c in ipairs(chunks) do
    out[#out + 1] = c[1]
  end
  return table.concat(out)
end

local function pad(s, w)
  local n = vim.fn.strdisplaywidth(s)
  return n < w and (s .. string.rep(" ", w - n)) or s
end

--- Whether select() will use the snacks picker.
function M.uses_snacks()
  return has_snacks() and config.options.picker ~= "select"
end

--- What's typed in a snacks picker's search box.
local function typed(picker)
  local ok, text = pcall(function()
    return picker.input:get()
  end)
  return ok and type(text) == "string" and text or ""
end

--- An open snacks picker, for keys that change it in place:
---   set(items, title)  show these rows under this title (what's typed still filters)
---   close()            close it
---   open()             whether it's still open
local function handle(picker)
  return {
    set = function(items, title)
      if picker.closed then
        return
      end
      for _, it in ipairs(items) do
        it.text = it.text or plain(it.chunks)
      end
      picker.opts.items = items
      picker.title = title or picker.title
      picker:find()
    end,
    close = function()
      if not picker.closed then
        picker:close()
      end
    end,
    open = function()
      return not picker.closed
    end,
    -- Empty the search box, so what was typed doesn't go on filtering new rows.
    clear = function()
      pcall(function()
        picker.input:set("", "")
      end)
    end,
  }
end

--- Generic select. items: { chunks, text?, preview_lines?, preview_cmd?, ... }
--- opts.keys: { { lhs, desc, run = function(typed_text, picker?), stay? } } extra keys in
--- the snacks picker. Each closes it and runs with what was typed; with `stay` it stays
--- open and run also gets a handle to change it in place (see `handle`).
--- opts.fallback_items: items only vim.ui.select shows (it has no keys).
function M.select(items, opts, on_choice)
  opts = opts or {}
  if M.uses_snacks() then
    for _, it in ipairs(items) do
      it.text = it.text or plain(it.chunks)
    end
    local with_preview = opts.preview ~= false
    local actions, keys = {}, {}
    for i, k in ipairs(opts.keys or {}) do
      local name = "rift_key_" .. i
      actions[name] = {
        action = function(picker)
          local text = typed(picker)
          if k.stay then
            return k.run(text, handle(picker))
          end
          picker:close()
          vim.schedule(function()
            k.run(text)
          end)
        end,
        desc = k.desc,
      }
      keys[k.lhs] = { name, mode = { "i", "n" }, desc = k.desc }
    end
    _G.Snacks.picker.pick({
      source = "rift",
      title = opts.title,
      items = items,
      actions = next(actions) and actions or nil,
      win = next(keys) and { input = { keys = keys }, list = { keys = keys } } or nil,
      format = function(item)
        return item.chunks
      end,
      preview = with_preview and function(ctx)
        local it = ctx.item
        if it.preview_cmd then
          local ok = pcall(function()
            require("snacks.picker.preview").cmd(it.preview_cmd, ctx, { ft = "git" })
          end)
          if ok then
            return
          end
        end
        ctx.preview:reset()
        ctx.preview:set_lines(it.preview_lines or {})
        ctx.preview:set_title(it.preview_title or opts.title)
        ctx.preview:highlight({ ft = "markdown" })
      end or nil,
      layout = with_preview and { preset = "default" } or { preset = "select" },
      confirm = function(picker, item)
        picker:close()
        if item then
          vim.schedule(function()
            on_choice(item)
          end)
        end
      end,
    })
    return
  end
  items = vim.list_extend(vim.list_extend({}, items), opts.fallback_items or {})
  for _, it in ipairs(items) do
    it.text = it.text or plain(it.chunks)
  end
  vim.ui.select(items, {
    prompt = opts.title,
    format_item = function(item)
      return vim.trim((plain(item.chunks):gsub("%s+", " ")))
    end,
  }, function(item)
    if item then
      on_choice(item)
    end
  end)
end

-- Targets ------------------------------------------------------------------------

local function load(ctx, spec)
  if ctx.view and ctx.view:valid() then
    ctx.view:load(spec)
  else
    require("rift").open(spec, { adapter = ctx.adapter })
  end
end

local function history(ctx, path)
  if ctx.view and ctx.view:valid() then
    ctx.view:load_history(path)
  else
    require("rift").history(path, { adapter = ctx.adapter })
  end
end

-- Sub-pickers ---------------------------------------------------------------------

local function commit_items(a, commits)
  local items = {}
  for i, c in ipairs(commits) do
    local mark = c.wc and "@" or "○"
    local chunks = {
      { mark .. " ", c.wc and "RiftAccent" or "RiftDot" },
      { pad(c.short, 9), "RiftHash" },
      { c.subject or "", "RiftFile" },
    }
    if c.bookmarks then
      chunks[#chunks + 1] = { "  " .. c.bookmarks, "RiftTag" }
    end
    chunks[#chunks + 1] = { "  " .. (c.author or "") .. " · " .. (c.date or ""), "RiftDim" }
    items[#items + 1] = {
      chunks = chunks,
      text = table.concat({ c.short, c.subject or "", c.author or "", c.bookmarks or "" }, " "),
      preview_cmd = a:show_cmd(c.id),
      commit = c,
      index = i,
    }
  end
  return items
end

--- Branch commits (or all history once widened), with a last row to widen.
local function scoped_commits(ctx, all, title, on_choice)
  util.spawn(function()
    local a = ctx.adapter
    local commits, info = a:log({ all = all })
    info = info or {}
    if #commits == 0 and info.all then
      return util.notify("no commits yet")
    end
    local items = commit_items(a, commits)
    local scope = info.base and (" · since " .. info.trunk) or info.all and " · all history" or ""
    if not info.all then
      items[#items + 1] = {
        chunks = { { "⋯ ", "RiftKey" }, { #commits == 0 and "No commits on this branch yet · show all history" or "Older commits · show all history", "RiftDim" } },
        text = "older commits all history",
        preview_lines = { "# All history", "", ("Lists up to %d commits from the whole history."):format(config.options.log_limit) },
        widen = true,
      }
    end
    M.select(items, { title = title .. scope }, function(item)
      if item.widen then
        return scoped_commits(ctx, true, title, on_choice)
      end
      on_choice(commits, item)
    end)
  end)
end

local function pick_commit(ctx)
  scoped_commits(ctx, false, "Rift: one commit", function(commits, item)
    if ctx.view and ctx.view:valid() then
      ctx.view:load_commit_in(commits, item.index)
    else
      require("rift").open_commit(commits, item.index, { adapter = ctx.adapter })
    end
  end)
end

local function pick_range(ctx)
  local a = ctx.adapter
  scoped_commits(ctx, false, "Rift: range · oldest commit", function(commits, first)
    local newer = {}
    for i = 1, first.index do
      newer[#newer + 1] = commits[i]
    end
    M.select(commit_items(a, newer), { title = "Rift: range · newest commit" }, function(last)
      util.spawn(function()
        local oldest, newest = first.commit, last.commit
        local parent = a:parent(oldest.id)
        load(ctx, {
          kind = "range",
          left = parent,
          right = newest.id,
          merge_base = false,
          left_name = oldest.short .. "^",
          right_name = newest.short,
        })
      end)
    end)
  end)
end

local REF_ICON = { ["local"] = "⎇", remote = "⇡", tag = "◆" }

local function pick_ref(ctx)
  util.spawn(function()
    local a = ctx.adapter
    local refs = a:refs()
    if #refs == 0 then
      return util.notify(a.kind == "jj" and "no bookmarks" or "no branches")
    end
    local w = 0
    for _, r in ipairs(refs) do
      w = math.max(w, vim.fn.strdisplaywidth(r.name))
    end
    w = math.min(w + 2, 40)
    local items = {}
    for _, r in ipairs(refs) do
      items[#items + 1] = {
        chunks = {
          { (REF_ICON[r.kind] or "•") .. " ", "RiftKey" },
          { pad(r.name, w), "RiftRev" },
          { pad(r.date or "", 16), "RiftDim" },
          { r.subject or "", "RiftFile" },
        },
        text = r.name .. " " .. (r.subject or ""),
        preview_cmd = a:show_cmd(r.id),
        ref = r,
      }
    end
    local what = a.kind == "jj" and "bookmark" or "branch"
    M.select(items, { title = "Rift: compare with " .. what }, function(item)
      load(ctx, { kind = "range", left = item.ref.name, merge_base = config.options.merge_base })
    end)
  end)
end

local function custom(ctx)
  vim.ui.input({ prompt = "Rift: ", completion = "customlist,v:lua.require'rift'.complete" }, function(input)
    if input and vim.trim(input) ~= "" then
      load(ctx, require("rift.spec").parse(input))
    end
  end)
end

-- Presets -----------------------------------------------------------------------------

local function preset(icon, label, desc, preview, run)
  return {
    chunks = vim.list_extend({ { icon .. " ", "RiftKey" }, { pad(label, 26), "RiftFile" } }, desc),
    text = label,
    preview_lines = preview,
    preview_title = label,
    run = run,
  }
end

local function rev(s)
  return { s, "RiftRev" }
end

local function arrow()
  return { " → ", "RiftArrow" }
end

--- Open the preset picker. `view` is the current rift view, if any.
function M.open(view, opts)
  opts = opts or {}
  local a = view and view.adapter
  if not a then
    local err
    a, err = require("rift.vcs").detect(opts.path or vim.fn.expand("%:p:h"))
    if not a then
      return util.warn(err)
    end
  end
  local ctx = { view = view, adapter = a }
  util.spawn(function()
    a:snapshot()
    local res = util.all({
      function()
        return a:upstream() or false
      end,
      function()
        return a:trunk() or false
      end,
    })
    local up, trunk = res[1] or nil, res[2] or nil
    local mb = config.options.merge_base
    local jj = a.kind == "jj"
    local wc = jj and "@" or "working tree"
    local path = view and view:current_path()
    if not path then
      local name = vim.api.nvim_buf_get_name(0)
      path = name ~= "" and util.relpath(a.root, vim.fs.normalize(name)) or nil
    end
    local mb_tag = mb and { "  merge base", "RiftTag" } or { "" }
    local items = {
      preset("●", "Working copy changes", { rev(jj and "@-" or "HEAD"), arrow(), rev(wc) }, {
        "# Working copy changes",
        "",
        jj and "Everything in `@` compared with its parent `@-`." or "Everything not committed yet: staged, unstaged and untracked.",
        "",
        "The right side is your real file. Edit and save as usual.",
      }, function()
        load(ctx, { kind = "working" })
      end),
    }
    if up then
      items[#items + 1] = preset("⇡", "Branch vs remote", { rev(up), arrow(), rev(wc), mb_tag }, {
        "# Branch vs remote",
        "",
        ("Your work compared with `%s`, the pushed copy of this branch."):format(up),
        "",
        "Shows what you haven't pushed yet, uncommitted edits included.",
      }, function()
        load(ctx, { kind = "range", left = up, merge_base = mb })
      end)
    end
    if trunk then
      items[#items + 1] = preset("⎇", "Branch vs trunk", { rev(trunk), arrow(), rev(wc), mb_tag }, {
        "# Branch vs trunk",
        "",
        ("Your branch compared with `%s`%s."):format(trunk, mb and ", from the point where it forked" or ""),
        "",
        "This is what a PR of your branch would show.",
        "",
        "Press `]r` / `[r` in the view to step through it commit by commit.",
      }, function()
        load(ctx, { kind = "range", left = trunk, merge_base = mb })
      end)
    end
    local what = jj and "bookmark" or "branch"
    items[#items + 1] = preset("⑂", "Compare with " .. what .. "…", { { "pick any " .. what, "RiftDim" } }, {
      "# Compare with a " .. what,
      "",
      ("Pick any %s (local or remote) and compare it with %s%s."):format(what, wc, mb and ", from the merge base" or ""),
      "",
      "`m` in the view switches between merge base and a direct diff.",
    }, function()
      pick_ref(ctx)
    end)
    items[#items + 1] = preset("◉", "One commit…", { { "pick from the log", "RiftDim" } }, {
      "# One commit",
      "",
      "Pick a commit on this branch and see just its changes.",
      "The last row widens the list to all history.",
      "",
      "`]r` / `[r` then step to newer and older commits.",
    }, function()
      pick_commit(ctx)
    end)
    items[#items + 1] = preset("⋯", "Commit range…", { { "pick oldest, then newest", "RiftDim" } }, {
      "# Commit range",
      "",
      "Pick the oldest commit, then the newest. Rift shows everything",
      "from just before the oldest up to the newest.",
    }, function()
      pick_range(ctx)
    end)
    if path and path ~= "" then
      items[#items + 1] = preset("◷", "File history", { { path, "RiftPath" } }, {
        "# File history",
        "",
        ("Every commit that touched `%s`, newest first%s."):format(path, jj and "" or ", following renames"),
      }, function()
        history(ctx, path)
      end)
    end
    items[#items + 1] = preset("✎", "Type a revision…", {
      rev(jj and "trunk()..@" or "HEAD~3"),
      { ", ", "RiftDim" },
      rev(jj and "main@origin..." or "main..."),
    }, {
      "# Type a revision",
      "",
      "- `A` compares A with the working copy",
      "- `A..B` compares A with B",
      "- `A...B` compares B with where it forked from A",
      "",
      jj and "Any jj revset works, e.g. `trunk()..@` or `@--`." or "Any git revision works, e.g. `HEAD~3`, `origin/main`, a hash.",
    }, function()
      custom(ctx)
    end)
    M.select(items, { title = "Rift: compare" }, function(item)
      item.run()
    end)
  end)
end

M._pick_ref = pick_ref
M._pick_commit = pick_commit
M._pick_range = pick_range

return M
