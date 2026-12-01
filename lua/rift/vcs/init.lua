local M = {}

---@param path? string file or directory to start from (default: cwd)
---@param prefer? "auto"|"git"|"jj"
---@return table? adapter, string? err
function M.detect(path, prefer)
  prefer = prefer or require("rift.config").options.vcs or "auto"
  path = path and path ~= "" and vim.fs.normalize(vim.fn.fnamemodify(path, ":p")) or vim.uv.cwd()
  local root = vim.fs.root(path, { ".jj", ".git" })
  if not root then
    return nil, "not inside a git or jj repository"
  end
  local has_jj = vim.uv.fs_stat(root .. "/.jj") ~= nil
  local has_git = vim.uv.fs_stat(root .. "/.git") ~= nil
  local kind
  if prefer == "git" and has_git then
    kind = "git"
  elseif prefer == "jj" and has_jj then
    kind = "jj"
  else
    kind = has_jj and "jj" or "git"
  end
  if vim.fn.executable(kind) ~= 1 then
    if kind == "jj" and has_git and vim.fn.executable("git") == 1 then
      kind = "git"
    else
      return nil, ("`%s` is not on your PATH"):format(kind)
    end
  end
  return require("rift.vcs." .. kind).new(root)
end

return M
