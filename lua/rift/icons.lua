-- File icons from mini.icons or nvim-web-devicons, when installed.
local config = require("rift.config")

local M = {}

local provider -- "mini" | "devicons" | false

local function detect()
  if provider ~= nil then
    return provider
  end
  if _G.MiniIcons then
    provider = "mini"
  elseif pcall(require, "nvim-web-devicons") then
    provider = "devicons"
  else
    provider = false
  end
  return provider
end

function M.enabled()
  local opt = config.options.icons.files
  if opt == false then
    return false
  end
  return detect() ~= false
end

---@return string icon, string? hl
function M.file(path)
  if not M.enabled() then
    return "", nil
  end
  if detect() == "mini" then
    local icon, hl = _G.MiniIcons.get("file", path)
    return icon, hl
  end
  local devicons = require("nvim-web-devicons")
  local name = path:match("[^/]*$")
  local ext = name:match("%.([^.]+)$")
  local icon, hl = devicons.get_icon(name, ext, { default = true })
  return icon or "", hl
end

function M.folder(open)
  local o = config.options.icons
  if open then
    return o.folder_open or "▾"
  end
  return o.folder_closed or "▸"
end

--- Reset provider detection (tests, or after lazy-loading an icon plugin).
function M.reset()
  provider = nil
end

return M
