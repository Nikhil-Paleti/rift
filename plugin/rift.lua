if vim.g.loaded_rift then
  return
end
vim.g.loaded_rift = true

local function rift()
  return require("rift")
end

vim.api.nvim_create_user_command("Rift", function(o)
  rift().open(o.args)
end, {
  nargs = "*",
  desc = "rift: status of your changes, or diff a revision / range (A, A..B, A...B)",
  complete = function(lead)
    return rift().complete(lead)
  end,
})

vim.api.nvim_create_user_command("RiftPick", function()
  rift().pick()
end, { desc = "rift: pick what to compare" })

vim.api.nvim_create_user_command("RiftHistory", function(o)
  rift().history(o.args ~= "" and o.args or nil)
end, { nargs = "?", complete = "file", desc = "rift: history of a file (default: current buffer)" })

vim.api.nvim_create_user_command("RiftLog", function(o)
  rift().log({ revs = o.args ~= "" and o.args or nil })
end, {
  nargs = "*",
  desc = "rift: commit graph of this branch from its merge base (or a revset / range)",
  complete = function(lead)
    return rift().complete(lead)
  end,
})

vim.api.nvim_create_user_command("RiftBranches", function()
  rift().branches()
end, { desc = "rift: branches and remotes (push, fetch, pull)" })

vim.api.nvim_create_user_command("RiftStash", function()
  rift().stash()
end, { desc = "rift: stashes (git) or the operation log (jj)" })

vim.api.nvim_create_user_command("RiftPR", function(o)
  rift().pr(o.args ~= "" and o.args or nil)
end, {
  nargs = "?",
  complete = function(lead)
    return require("rift.ghlist").complete(require("rift.pr").views, lead)
  end,
  desc = "rift: review a GitHub PR (number), or list PRs: mine, closed, review (requests) or all",
})

vim.api.nvim_create_user_command("RiftIssues", function(o)
  rift().issues(o.args ~= "" and o.args or nil)
end, {
  nargs = "?",
  complete = function(lead)
    return require("rift.ghlist").complete(require("rift.issues").views, lead)
  end,
  desc = "rift: read a GitHub issue (number), or list issues: mine, closed, assigned, all or all-closed",
})

vim.api.nvim_create_user_command("RiftClose", function()
  rift().close()
end, { desc = "rift: close the rift tab" })
