-- The commit editor: a split at the bottom of the rift tab where you write a
-- message. :w or <C-s> commits, q cancels and keeps the draft.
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
  if state.win and api.nvim_win_is_valid(state.win) then
    pcall(api.nvim_win_close, state.win, true)
  end
  if state.buf and api.nvim_buf_is_valid(state.buf) then
    pcall(api.nvim_buf_delete, state.buf, { force = true })
  end
  M.current = nil
end

local function fail(what, res)
  util.warn(what .. ": " .. util.first_line(res.stderr ~= "" and res.stderr or res.stdout):gsub("^error: ", ""):gsub("^Error: ", ""):gsub("^fatal: ", ""))
end

local function submit(state)
  if state.busy then
    return
  end
  local view, a, kind = state.view, state.view.adapter, state.kind
  local msg = strip(api.nvim_buf_get_lines(state.buf, 0, -1, false), comment_char(a))
  if msg == "" and a.kind == "git" then
    return util.warn("the message is empty: nothing was committed")
  end
  state.busy = true
  util.spawn(function()
    local res
    if a.kind == "jj" then
      a:snapshot()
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
      elseif state.all then
        args[#args + 1] = "--all"
      end
      res = a:run(args, { stdin = msg .. "\n", env = { GIT_EDITOR = "true" } })
    end
    state.busy = false
    if res.code ~= 0 then
      return fail("couldn't " .. TITLES[kind], res)
    end
    M.drafts[a.root .. ":" .. kind] = nil
    close(state)
    local subject = vim.split(msg, "\n", { plain = true })[1]
    local done = {
      commit = a.kind == "jj" and "committed @: " or "committed: ",
      amend = "amended HEAD: ",
      reword = "reworded HEAD: ",
      describe = "described @: ",
    }
    util.notify(done[kind] .. (subject ~= "" and subject or "(no description)"))
    require("rift.ops").refresh_all()
  end)
end

--- Open the editor. kind: "commit" | "amend" | "reword" | "describe".
function M.open(view, kind)
  local a = view.adapter
  if M.current then
    close(M.current)
  end
  util.spawn(function()
    local initial
    local key = a.root .. ":" .. kind
    if M.drafts[key] then
      initial = M.drafts[key]
    elseif a.kind == "jj" then
      a:snapshot()
      initial = vim.split(a:message(a.wc) or "", "\n", { plain = true })
    elseif kind == "amend" or kind == "reword" then
      if not (view.status_info and view.status_info.head.id) then
        return util.notify("there's no commit to " .. kind .. " yet")
      end
      initial = vim.split(a:message("HEAD") or "", "\n", { plain = true })
    else
      initial = { "" }
    end
    while #initial > 1 and initial[#initial] == "" do
      initial[#initial] = nil
    end
    local comments, files = summary(view, kind)
    if a.kind == "git" and kind == "commit" and #files == 0 then
      return util.notify("nothing to commit: stage changes with s first")
    end
    local state = { view = view, kind = kind, all = a.kind == "git" and kind == "commit" and #section(view, "staged") == 0 }
    local buf = api.nvim_create_buf(false, true)
    state.buf = buf
    vim.bo[buf].buftype = "acwrite"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].swapfile = false
    pcall(api.nvim_buf_set_name, buf, "rift://" .. kind .. "/" .. a.root)
    local lines = vim.list_extend(vim.deepcopy(initial), comments)
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modified = false
    pcall(function()
      vim.bo[buf].filetype = a.kind == "jj" and "jjdescription" or "gitcommit"
    end)
    if view:valid() then
      api.nvim_set_current_win(view.wins.right)
    end
    vim.cmd("botright 14split")
    state.win = api.nvim_get_current_win()
    api.nvim_win_set_buf(state.win, buf)
    vim.wo[state.win].winfixheight = true
    vim.wo[state.win].spell = true
    local function k(key_, text)
      return "%#RiftKey#" .. key_ .. "%#RiftDim# " .. text
    end
    vim.wo[state.win].winbar = "%#RiftWinbarRev# " .. TITLES[kind] .. " %#RiftWinbarSep#│ "
      .. table.concat({ k("<C-s>", kind == "describe" and "save" or kind), k("q", "cancel") }, "  ")
      .. (a.kind == "git" and kind == "commit" and ("  " .. k("<C-a>", "amend instead")) or "")
    M.current = state
    api.nvim_win_set_cursor(state.win, { 1, #(initial[1] or "") })
    local opts = { buffer = buf, silent = true, nowait = true }
    vim.keymap.set({ "n", "i" }, "<C-s>", function()
      vim.cmd("stopinsert")
      submit(state)
    end, opts)
    vim.keymap.set("n", "q", function()
      local text = api.nvim_buf_get_lines(buf, 0, -1, false)
      local body = {}
      for _, l in ipairs(text) do
        if l:sub(1, #comment_char(a)) ~= comment_char(a) then
          body[#body + 1] = l
        end
      end
      if strip(body, comment_char(a)) ~= "" and strip(body, comment_char(a)) ~= strip(initial, comment_char(a)) then
        M.drafts[key] = body
        util.notify("draft kept: " .. (a.kind == "jj" and "d" or "c") .. " opens it again")
      end
      close(state)
    end, opts)
    if a.kind == "git" and kind == "commit" then
      vim.keymap.set({ "n", "i" }, "<C-a>", function()
        local body = api.nvim_buf_get_lines(buf, 0, -1, false)
        if strip(body, "#") ~= "" then
          M.drafts[a.root .. ":amend"] = vim.tbl_filter(function(l)
            return l:sub(1, 1) ~= "#"
          end, body)
        end
        vim.cmd("stopinsert")
        close(state)
        M.open(view, "amend")
      end, opts)
    end
    api.nvim_create_autocmd("BufWriteCmd", {
      buffer = buf,
      callback = function()
        submit(state)
      end,
    })
    if (initial[1] or "") == "" then
      vim.cmd("startinsert")
    end
  end)
end

return M
