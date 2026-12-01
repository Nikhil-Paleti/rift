# rift

A diff viewer for Neovim that speaks both **git** and **jj**. Every comparison
(working copy, branch vs remote, branch vs trunk, one commit, a range, a file's
history) opens in the same screen: a file panel, the old side, and your side.

- jj first: a repo with `.jj` uses jj (colocated repos too), anything else uses git.
- Branch compares start from the merge base, so you see only your changes. `m` flips it.
- `]r` / `[r` step through a range one commit at a time. `]c` / `[c` stay hunk jumps.
- The working-copy side is your real buffer: edit, `:w`, and the panel refreshes.
- Everything runs async through `vim.system`, so big repos never block the editor.
- Colors come from your colorscheme (`Added`, `Removed`, `Diff*`, `Directory`, …).

## Install

lazy.nvim:

```lua
{
  "Nikhil-Paleti/rift.nvim",
  cmd = { "Rift", "RiftPick", "RiftHistory", "RiftClose" },
  opts = {},
  keys = {
    { "<leader>gd", "<cmd>Rift<cr>", desc = "Diff working copy" },
    { "<leader>gD", "<cmd>RiftPick<cr>", desc = "Diff: pick what to compare" },
    { "<leader>gh", "<cmd>RiftHistory<cr>", desc = "File history" },
  },
}
```

Needs Neovim 0.10+, and `git` and/or `jj` on your PATH. Optional:
[snacks.nvim](https://github.com/folke/snacks.nvim) for the picker with previews
(falls back to `vim.ui.select`), and mini.icons or nvim-web-devicons for file icons.

## Commands

| Command | Compares |
| --- | --- |
| `:Rift` | working copy changes (`HEAD` or `@-` → working copy) |
| `:Rift main` | `main` → working copy |
| `:Rift main...` | from the merge base of `main` → working copy |
| `:Rift HEAD~3..HEAD` | two points, directly |
| `:Rift trunk()..@` | any jj revset or git revision |
| `:RiftPick` | the picker (presets, branches, commits, ranges) |
| `:RiftHistory [path]` | a file's history (default: current buffer) |
| `:RiftClose` | close the rift tab |

An omitted side means the working copy. `...` diffs from the merge base, `..`
is a direct diff.

## Keys

In the panel (`?` shows them all):

| Key | Does |
| --- | --- |
| `<CR>` `o` `l` | open file / fold folder |
| `h` | fold folder |
| `<Tab>` `<S-Tab>` | next / previous file |
| `p` | pick what to compare |
| `m` | merge base ⇄ direct diff |
| `]r` `[r` | step to newer / older commit |
| `<BS>` | back to the whole range (or out of history) |
| `H` | history of this file |
| `O` | open the whole commit (from history) |
| `zM` `zR` | fold / unfold all |
| `i` | tree or flat list |
| `gf` | edit the file in your previous tab |
| `y` | copy path |
| `R` | refresh |
| `q` | close |

In the diff windows: `<Tab>`, `<S-Tab>`, `]r`, `[r`, `<leader>e` (focus panel),
`<leader>b` (show / hide panel), `<leader>p` (pick), `g?` (help). Your own
buffer-local mappings on those keys come back when rift closes.

## Configuration

Defaults:

```lua
require("rift").setup({
  vcs = "auto",          -- "auto" (jj when .jj exists) | "git" | "jj"
  picker = "auto",       -- "auto" (snacks if installed) | "snacks" | "select"
  merge_base = true,     -- branch compares start at the merge base
  focus = "panel",       -- where the cursor goes after opening a file: "panel" | "diff"
  panel = { position = "left", width = 38, tree = true, compact_dirs = true },
  git = { untracked = true },
  log_limit = 300,
  history_limit = 500,
  max_file_size = 4 * 1024 * 1024,
  keymaps = {
    panel = { ["<CR>"] = "select", q = "close" --[[ … ]] },
    diff = { ["<Tab>"] = "next_file" --[[ … ]] },
  },
})
```

Set any key to `false` to unmap it. Highlight groups are all `Rift*` and link
to standard groups by default, so you can override any of them.

## Tests

```sh
./tests/run.sh            # needs git; jj tests run when jj is installed
./tests/run.sh history    # only tests whose name contains "history"
```

The tests build real temporary git and jj repos and drive rift headlessly.

## Roadmap

Replacing lazygit: a status view with hunk and line staging (squash / split in
jj), commit and describe, a log graph with actions, branches and remotes,
stash and the jj op log, reordering, and conflict resolution. See the design page.
