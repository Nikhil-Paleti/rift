-- Highlight groups. Everything links to standard groups so rift follows the
-- colorscheme; the two accent groups are derived from it and recomputed on
-- :colorscheme. Override any group in your config after setup.
local M = {}

local links = {
  RiftNormal = "NormalFloat",
  RiftTitle = "Title",
  RiftBrand = "Function",
  RiftDim = "Comment",
  RiftRev = "Statement",
  RiftUnfetched = "Comment", -- a remote branch seen by name whose commits aren't here
  RiftArrow = "Comment",
  RiftHash = "Identifier",
  RiftPath = "Directory",
  RiftDir = "Directory",
  RiftChevron = "Comment",
  RiftFile = "Normal",
  RiftKey = "Special",
  RiftTag = "DiagnosticHint",
  RiftAdded = "Added",
  RiftRemoved = "Removed",
  RiftStatusM = "Changed",
  RiftStatusA = "Added",
  RiftStatusD = "Removed",
  RiftStatusR = "DiagnosticInfo",
  RiftStatusC = "DiagnosticInfo",
  RiftStatusU = "DiagnosticHint",
  RiftStatusX = "DiagnosticError",
  RiftWinbarRev = "Statement",
  RiftWinbarSep = "Comment",
  RiftWinbarPath = "WinBar",
  RiftWinbarBadge = "Comment",
  RiftHelpSection = "Title",
  RiftHelpKey = "Special",
  RiftBorder = "FloatBorder",
  RiftDot = "Comment",
  RiftGraph = "Comment",
  RiftGraphNode = "Identifier",
  RiftGraphTrunk = "Comment",
  RiftTagRemote = "DiagnosticInfo",
  RiftTagTag = "DiagnosticWarn",
  RiftBase = "DiagnosticHint",
  RiftConflictMarker = "DiffText",
  RiftConflictOurs = "DiffAdd",
  RiftConflictTheirs = "DiffChange",
  RiftConflictBase = "DiffDelete",
  RiftPRThread = "DiagnosticInfo",
  RiftPRAuthor = "Identifier",
  RiftPRBody = "Normal",
  RiftPRPending = "DiagnosticWarn",
  RiftPRResolved = "Comment",
}

local function get(name)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  return ok and hl or {}
end

function M.setup()
  for group, target in pairs(links) do
    vim.api.nvim_set_hl(0, group, { link = target, default = true })
  end
  -- Older colorschemes may lack Added/Changed/Removed.
  for _, pair in ipairs({ { "Added", "DiffAdd" }, { "Changed", "DiffChange" }, { "Removed", "DiffDelete" } }) do
    if vim.tbl_isempty(get(pair[1])) then
      vim.api.nvim_set_hl(0, pair[1], { link = pair[2], default = true })
    end
  end
  -- Accent: the current file marker and name, bold in the colorscheme's
  -- "warm" color (Constant is orange/peach in most themes).
  local accent = get("Constant").fg or get("Title").fg
  vim.api.nvim_set_hl(0, "RiftAccent", { fg = accent, default = true })
  vim.api.nvim_set_hl(0, "RiftCurrent", { fg = accent, bold = true, default = true })
  vim.api.nvim_set_hl(0, "RiftGraphHead", { fg = accent, bold = true, default = true })
  vim.api.nvim_set_hl(0, "RiftStrong", { fg = get("Normal").fg, bold = true, default = true })
  vim.api.nvim_set_hl(0, "RiftBrandBold", { fg = get("Function").fg, bold = true, default = true })
  -- The view you're on, in the header bar: a pill in the brand color.
  vim.api.nvim_set_hl(0, "RiftTabActive", { fg = get("Function").fg, reverse = true, bold = true, default = true })
end

return M
