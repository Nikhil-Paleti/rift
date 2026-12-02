-- Headless test runner:  nvim --headless --clean -l tests/run.lua [filter]
local root = vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")))
vim.opt.rtp:prepend(root)
package.path = root .. "/?.lua;" .. package.path
vim.o.swapfile = false
vim.o.shortmess = vim.o.shortmess .. "WAF"
vim.cmd("runtime plugin/rift.lua")

local errors = {}
local real_notify = vim.notify
vim.notify = function(msg, level)
  table.insert(require("tests.helpers").notes, msg)
  if level == vim.log.levels.ERROR then
    errors[#errors + 1] = msg
  end
end

local filter = arg[1]
local files = vim.fn.globpath(root .. "/tests", "test_*.lua", false, true)
table.sort(files)

local passed, failed, failures = 0, 0, {}
for _, file in ipairs(files) do
  local suite = dofile(file)
  local name = vim.fn.fnamemodify(file, ":t:r")
  for _, case in ipairs(suite) do
    local full = name .. " › " .. case[1]
    if not filter or full:find(filter, 1, true) then
      errors = {}
      require("tests.helpers").notes = {}
      -- Each test keeps its review drafts in a fresh folder, never in your real state dir.
      require("rift.pr").store_dir = vim.fn.tempname() .. "-review"
      require("rift.pr").drafts = {}
      local ok, err = xpcall(case[2], debug.traceback)
      if ok and #errors > 0 then
        ok, err = false, "errors were reported:\n" .. table.concat(errors, "\n")
      end
      pcall(require("tests.helpers").reset)
      if ok then
        passed = passed + 1
        io.write("  ok    " .. full .. "\n")
      else
        failed = failed + 1
        failures[#failures + 1] = { full, err }
        io.write("  FAIL  " .. full .. "\n")
      end
    end
  end
end

for _, f in ipairs(failures) do
  io.write("\n--- " .. f[1] .. "\n" .. tostring(f[2]) .. "\n")
end
io.write(("\n%d passed, %d failed\n"):format(passed, failed))
vim.notify = real_notify
vim.fn.delete(require("tests.helpers").tmp_root, "rf")
vim.cmd((failed > 0 and "cquit 1" or "qall!"))
