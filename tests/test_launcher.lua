-- The `rift` shell command: run it for real with a headless nvim, and read back
-- what it opened.
local H = require("tests.helpers")

local root = vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")))
local bin = root .. "/bin/rift"

--- Run `rift <args>` in `dir`. `probe` is Lua run 1.5 s after start, which can
--- call report(table) to send back a value; nvim quits after it unless the
--- probe already made it exit. Returns the report and the exit code.
local function rift(dir, args, probe)
  local out = vim.fn.tempname()
  local lua = ([[lua vim.defer_fn(function()
    local function report(t) vim.fn.writefile({ vim.json.encode(t) }, %q) end
    %s
    vim.defer_fn(function() vim.cmd("qa!") end, 1500)
  end, 1500)]]):format(out, probe or "")
  local cmd = vim.list_extend({ bin }, args)
  vim.list_extend(cmd, { "--", "-c", lua })
  local res = vim.system(cmd, { cwd = dir, text = true, env = { RIFT_NVIM = "nvim --headless --clean" } }):wait(20000)
  local got = vim.fn.filereadable(out) == 1 and vim.json.decode(vim.fn.readfile(out)[1]) or nil
  return got, res.code, res
end

local WHAT = [[report({ ft = vim.bo.filetype, name = vim.api.nvim_buf_get_name(0), tabs = vim.fn.tabpagenr("$"), cwd = vim.fn.getcwd() })]]

local cases = {
  {
    "rift with no arguments opens the status view, in one tab",
    function()
      local dir = H.git_repo()
      local got, code = rift(dir, {}, WHAT)
      H.eq(0, code)
      H.ok(got, "nvim reported back")
      H.contains(got.name, "rift://panel")
      H.eq(1, got.tabs)
    end,
  },
  {
    "rift log, rift branches and rift stash open their views",
    function()
      local dir = H.git_repo()
      H.eq("riftlog", rift(dir, { "log" }, WHAT).ft)
      H.contains(rift(dir, { "branches" }, WHAT).name, "rift://")
      H.contains(rift(dir, { "stash" }, WHAT).name, "rift://")
    end,
  },
  {
    "rift <range> diffs it; -C runs in another directory",
    function()
      local dir = H.git_repo()
      local got = rift(vim.fn.tempname():match("^(.*)/"), { "-C", dir, "main...feature" }, [[
        local v = require("rift.view").get()
        report({ cwd = vim.fn.getcwd(), files = v and #v.files or -1, tabs = vim.fn.tabpagenr("$") })]])
      H.ok(got, "nvim reported back")
      H.eq(vim.uv.fs_realpath(dir), vim.uv.fs_realpath(got.cwd))
      H.eq(3, got.files)
    end,
  },
  {
    "closing the last rift view quits nvim",
    function()
      local dir = H.git_repo()
      local t = vim.uv.hrtime()
      local _, code = rift(dir, { "log" }, [[vim.api.nvim_feedkeys("q", "x", false)]])
      H.eq(0, code)
      H.ok((vim.uv.hrtime() - t) / 1e9 < 2.9, "nvim quit on its own, before the probe's own qa")
    end,
  },
  {
    "rift --help prints the usage; a symlinked rift still finds the plugin",
    function()
      local res = vim.system({ bin, "--help" }, { text = true }):wait()
      H.eq(0, res.code)
      H.contains(res.stdout, "rift log [revs]")
      local link = H.tmpdir("bin") .. "/rift"
      vim.uv.fs_symlink(bin, link)
      local dir = H.git_repo()
      local cmd = { link, "log", "--", "-c", ([[lua vim.defer_fn(function() vim.fn.writefile({ vim.bo.filetype }, %q) vim.cmd("qa!") end, 1500)]]):format(dir .. "/.ft") }
      vim.system(cmd, { cwd = dir, env = { RIFT_NVIM = "nvim --headless --clean" } }):wait(20000)
      H.eq("riftlog", vim.trim(H.read(dir, ".ft")))
    end,
  },
}

return cases
