-- The commit editor: a popup in the middle of the screen where you write a
-- message, over whatever rift screen you're on. :w or <C-s> commits, q cancels
-- and keeps the draft.
--
--   git  commit   what's staged (everything tracked when nothing is, like -a)
--        amend    the staged changes into HEAD, with a new message
--        reword   HEAD's message only (the index is left alone)
--   jj   describe @
--        commit   describe @ and start a new change on top of it
local api = vim.api
local util = require("rift.util")

local M = {}

--- Unsent messages by repo root and kind, kept when you cancel.
M.drafts = {}

local TITLES = {
  commit = "commit",
  amend = "amend HEAD",
  reword = "reword HEAD",
  describe = "describe @",
}

local function comment_char(a)
  return a.kind == "jj" and "JJ:" or "#"
end

local function strip(lines, cc)
  local out = {}
  for _, l in ipairs(lines) do
    if l:sub(1, #cc) ~= cc then
      out[#out + 1] = l
    end
  end
  local s = table.concat(out, "\n")
  s = s:gsub("^%s*\n", ""):gsub("%s+$", "")
  return s
end

local function section(view, name)
  for _, sec in ipairs(view.status_info and view.status_info.sections or {}) do
    if sec.name == name then
      return sec.files
    end
  end
  return {}
end

--- What the commit will contain, as comment lines.
local function summary(view, kind)
  local a = view.adapter
  local cc = comment_char(a)
  local out = { "", cc .. " Write the message above. :w or <C-s> " .. (kind == "reword" and "rewords" or kind == "describe" and "saves" or kind == "amend" and "amends" or "commits") .. ", q cancels (the draft is kept)." }
  local files, what
  if a.kind == "jj" then
    files = section(view, "wc")
    what = kind == "commit" and "Committing @, then starting a new change on top" or "Describing @"
  elseif kind == "reword" then
    files, what = {}, "Rewording HEAD only: staged changes stay staged"
  else
    files = section(view, "staged")
    what = kind == "amend" and "Amending HEAD with" or "Committing"
    if #files == 0 and kind == "commit" then
      files = section(view, "unstaged")
      what = "Nothing is staged, so this commits every tracked change (like -a)"
    end
  end
  local branch = a.kind == "git" and view.status_info and view.status_info.branch.name
  out[#out + 1] = cc .. " " .. what .. (branch and kind ~= "reword" and (" on " .. branch) or "") .. (#files > 0 and ":" or "")
  for i, f in ipairs(files) do
    if i > 30 then
      out[#out + 1] = ("%s   … and %d more"):format(cc, #files - 30)
      break
    end
    out[#out + 1] = ("%s   %s  %s"):format(cc, f.status, f.path)
  end
  return out, files
end

local function close(state)
  local back = state.win and api.nvim_get_current_win() == state.win and state.from
  if state.win and api.nvim_win_is_valid(state.win) then
    pcall(api.nvim_win_close, state.win, true)
  end
  if back and api.nvim_win_is_valid(back) then
    pcall(api.nvim_set_current_win, back)
  end
  if state.buf and api.nvim_buf_is_valid(state.buf) then
    pcall(api.nvim_buf_delete, state.buf, { force = true })
  end
  if M.current == state then
    M.current = nil
  end
end

local fail = util.fail
M.fail = fail

--- Where the popup goes: centred, up to 80 wide and 16 tall, smaller on a small screen.
local function place()
  local cols, lines = vim.o.columns, vim.o.lines - vim.o.cmdheight
  local width = math.max(20, math.min(80, cols - 8))
  local height = math.max(4, math.min(16, lines - 6))
  return {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((lines - height) / 2) - 1),
    col = math.max(0, math.floor((cols - width) / 2)),
  }
end

local function body_of(lines, cc)
  return vim.tbl_filter(function(l)
    return l:sub(1, #cc) ~= cc
  end, lines)
end

--- A message editor in a popup.
---@param opts { adapter: table, title: string, verb: string, initial: string[], comments: string[],
---  draft_key: string, allow_empty?: boolean, extra_keys?: table,
---  submit: fun(msg: string): (boolean, string?) } submit runs in a coroutine and
---  returns ok (true closes the editor) and a message to show.
function M.message(opts)
  local a = opts.adapter
  local cc = comment_char(a)
  if M.current then
    close(M.current)
  end
  local initial = M.drafts[opts.draft_key] or opts.initial
  while #initial > 1 and initial[#initial] == "" do
    initial[#initial] = nil
  end
  local state = { opts = opts }
  local buf = api.nvim_create_buf(false, true)
  state.buf = buf
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  pcall(api.nvim_buf_set_name, buf, "rift://" .. opts.draft_key)
  api.nvim_buf_set_lines(buf, 0, -1, false, vim.list_extend(vim.deepcopy(initial), opts.comments))
  vim.bo[buf].modified = false
  pcall(function()
    vim.bo[buf].filetype = a.kind == "jj" and "jjdescription" or "gitcommit"
  end)
  -- Closing the popup goes back to the window you opened it from.
  state.from = api.nvim_get_current_win()
  -- The keys sit on the popup's bottom border, the title on its top one.
  local footer = { { " " } }
  local function k(key, text)
    footer[#footer + 1] = { key, "RiftKey" }
    footer[#footer + 1] = { " " .. text .. "  ", "RiftDim" }
  end
  k("<C-s>", opts.verb)
  k("q", "cancel")
  for _, e in ipairs(opts.extra_keys or {}) do
    k(e[1], e[2])
  end
  local cfg = vim.tbl_extend("force", place(), {
    style = "minimal",
    border = "rounded",
    title = { { " " .. opts.title .. " ", "RiftWinbarRev" } },
    title_pos = "left",
    footer = footer,
    footer_pos = "right",
  })
  state.win = api.nvim_open_win(buf, true, cfg)
  -- The hint bar shows these keys, not the screen's, while you're in the popup.
  local hint_keys = { { "<C-s>", opts.verb }, { "q", "cancel, keep draft" } }
  for _, e in ipairs(opts.extra_keys or {}) do
    hint_keys[#hint_keys + 1] = { e[1], e[2] }
  end
  vim.w[state.win].rift_hints = require("rift.hintbar").format(hint_keys)
  require("rift.hintbar").update()
  vim.wo[state.win].spell = true
  vim.wo[state.win].wrap = true
  vim.wo[state.win].linebreak = true
  -- Stay centred when Neovim is resized.
  local group = api.nvim_create_augroup("rift_editor_" .. buf, { clear = true })
  api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      if api.nvim_win_is_valid(state.win) then
        pcall(api.nvim_win_set_config, state.win, place())
      end
    end,
  })
  api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    once = true,
    callback = function()
      pcall(api.nvim_del_augroup_by_id, group)
    end,
  })
  M.current = state
  api.nvim_win_set_cursor(state.win, { 1, #(initial[1] or "") })

  local function submit()
    if state.busy then
      return
    end
    local msg = strip(api.nvim_buf_get_lines(buf, 0, -1, false), cc)
    if msg == "" and not opts.allow_empty then
      return util.warn("the message is empty: nothing was changed")
    end
    state.busy = true
    util.spawn(function()
      local ok, note = opts.submit(msg)
      state.busy = false
      if not ok then
        return
      end
      M.drafts[opts.draft_key] = nil
      close(state)
      if note then
        util.notify(note)
      end
      require("rift.ops").refresh_all()
    end)
  end
  state.submit = submit

  local map = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set({ "n", "i" }, "<C-s>", function()
    vim.cmd("stopinsert")
    submit()
  end, map)
  vim.keymap.set("n", "q", function()
    local body = body_of(api.nvim_buf_get_lines(buf, 0, -1, false), cc)
    if strip(body, cc) ~= "" and strip(body, cc) ~= strip(opts.initial, cc) then
      M.drafts[opts.draft_key] = body
      util.notify("draft kept: it comes back next time")
    else
      -- Emptied (or back to where it started): drop the old draft.
      M.drafts[opts.draft_key] = nil
    end
    close(state)
  end, map)
  for _, e in ipairs(opts.extra_keys or {}) do
    vim.keymap.set({ "n", "i" }, e[1], function()
      vim.cmd("stopinsert")
      e[3](body_of(api.nvim_buf_get_lines(buf, 0, -1, false), cc), state)
    end, map)
  end
  api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = submit })
  if (initial[1] or "") == "" then
    vim.cmd("startinsert")
  end
  return state
end

M.close = close

local VERBS = { commit = "commit", amend = "amend", reword = "reword", describe = "save" }
local DONE = { amend = "amended HEAD: ", reword = "reworded HEAD: ", describe = "described @: " }

--- Open the editor from the status view. kind: "commit" | "amend" | "reword" | "describe".
function M.open(view, kind)
  local a = view.adapter
  util.spawn(function()
    local initial
    if a.kind == "jj" then
      -- One command: snapshot the working copy and read @'s description.
      local res = a:run({ "log", "--no-graph", "-r", "@", "-T", 'commit_id ++ "\\n" ++ description' }, true)
      local id, desc = (res.stdout or ""):match("^(%x+)\n(.*)$")
      if res.code ~= 0 or not id then
        return fail("couldn't read @", res)
      end
      a.wc = id
      initial = vim.split((desc:gsub("\n+$", "")), "\n", { plain = true })
    elseif kind == "amend" or kind == "reword" then
      if not (view.status_info and view.status_info.head.id) then
        return util.notify("there's no commit to " .. kind .. " yet")
      end
      initial = vim.split(a:message("HEAD") or "", "\n", { plain = true })
    else
      initial = { "" }
    end
    local comments, files = summary(view, kind)
    if a.kind == "git" and kind == "commit" and #files == 0 then
      return util.notify("nothing to commit: stage changes with s first")
    end
    local all = a.kind == "git" and kind == "commit" and #section(view, "staged") == 0
    local extra
    if a.kind == "git" and kind == "commit" then
      extra = {
        {
          "<C-a>",
          "amend instead",
          function(body, state)
            if strip(body, "#") ~= "" then
              M.drafts[a.root .. ":amend"] = body
            end
            close(state)
            M.open(view, "amend")
          end,
        },
      }
    end
    M.message({
      adapter = a,
      title = TITLES[kind],
      verb = VERBS[kind],
      initial = initial,
      comments = comments,
      draft_key = a.root .. ":" .. kind,
      allow_empty = a.kind == "jj",
      extra_keys = extra,
      submit = function(msg)
        local res
        if a.kind == "jj" then
          -- Both snapshot the working copy themselves.
          if kind == "commit" then
            res = a:run({ "commit", "-m", msg }, true)
          else
            res = a:run({ "describe", "-r", "@", "-m", msg }, true)
          end
        else
          local args = { "commit", "--cleanup=whitespace", "-F", "-" }
          if kind == "amend" then
            args[#args + 1] = "--amend"
          elseif kind == "reword" then
            vim.list_extend(args, { "--amend", "--only" })
          elseif all then
            args[#args + 1] = "--all"
          end
          res = a:run(args, { stdin = msg .. "\n", env = { GIT_EDITOR = "true" } })
        end
        if res.code ~= 0 then
          fail("couldn't " .. TITLES[kind], res)
          return false
        end
        local subject = vim.split(msg, "\n", { plain = true })[1]
        local done = DONE[kind] or (a.kind == "jj" and "committed @: " or "committed: ")
        return true, done .. (subject ~= "" and subject or "(no description)")
      end,
    })
  end)
end

return M
