# rift

A diff viewer for Neovim that speaks both **git** and **jj**. Every comparison
(working copy, branch vs remote, branch vs trunk, one commit, a range, a file's
history) opens in the same screen: a file panel, the old side, and your side.

- jj first: a repo with `.jj` uses jj (colocated repos too), anything else uses git.
- Branch compares start from the merge base, so you see only your changes. `m` flips it.
- `]r` / `[r` step through a range one commit at a time. `]c` / `[c` stay hunk jumps.
- The working-copy side is your real buffer: edit, `:w`, and the panel refreshes.
- A status view (`:Rift`) that replaces lazygit's: stage, unstage and discard
  whole files, single hunks or the lines you select (jj: squash into `@-`, split
  into a new change, or move into any change on the branch), then write the
  message in a split and `:w` to commit.
- Built for monorepos: logs, file history, pickers and commit stepping only look at
  your branch since its merge base with trunk (`trunk()..@` in jj). `W` widens.
- A commit graph (`:RiftLog`) from the merge base up: the cursor previews a commit,
  `<CR>` opens its diff, and `e` edits it (jj: `jj edit`; git: an interactive
  rebase that stops there, with `C` to finish and `A` to abort).
- Everything runs async through `vim.system`, so big repos never block the editor.
- Colors come from your colorscheme (`Added`, `Removed`, `Diff*`, `Directory`, …).

## Install

lazy.nvim:

```lua
{
  "Nikhil-Paleti/rift",
  cmd = { "Rift", "RiftPick", "RiftHistory", "RiftLog", "RiftClose" },
  opts = {},
  keys = {
    { "<leader>gs", "<cmd>Rift<cr>", desc = "Status" },
    { "<leader>gD", "<cmd>RiftPick<cr>", desc = "Diff: pick what to compare" },
    { "<leader>gh", "<cmd>RiftHistory<cr>", desc = "File history" },
    { "<leader>gl", "<cmd>RiftLog<cr>", desc = "Commit graph of this branch" },
  },
}
```

Needs Neovim 0.10+, and `git` and/or `jj` on your PATH. Optional:
[snacks.nvim](https://github.com/folke/snacks.nvim) for the picker with previews
(falls back to `vim.ui.select`), and mini.icons or nvim-web-devicons for file icons.

## Commands

| Command | Compares |
| --- | --- |
| `:Rift` | the status view: your changes, staging and the commit editor |
| `:Rift @` / `:Rift HEAD` | a plain diff of the working copy |
| `:Rift main` | `main` → working copy |
| `:Rift main...` | from the merge base of `main` → working copy |
| `:Rift HEAD~3..HEAD` | two points, directly |
| `:Rift trunk()..@` | any jj revset or git revision |
| `:RiftPick` | the picker (presets, branches, commits, ranges) |
| `:RiftHistory [path]` | a file's history on this branch (default: current buffer) |
| `:RiftLog [revs]` | the commit graph of this branch, or of a revset / range |
| `:RiftClose` | close the rift tab |

An omitted side means the working copy. `...` diffs from the merge base, `..`
is a direct diff.

## Keys

In the status view (`:Rift`, `?` shows them all):

| Key | git | jj |
| --- | --- | --- |
| `s` | stage the file or section | squash it into `@-` |
| `u` | unstage | undo the last operation |
| `S` | stage everything | split into a new change before `@` |
| `U` | unstage everything | |
| `m` | | move into another change on the branch |
| `x` | discard (asks first) | restore it (asks first, `u` undoes) |
| `c` | commit (everything tracked when nothing is staged) | describe `@` and start a new change |
| `a` | amend HEAD | |
| `d` | reword HEAD | describe `@` |
| `n` | | new change on top of `@` |
| `C` `A` | finish / abort an edit started from the graph | |
| `<CR>` on a section | fold / unfold it | |
| `1` `2` | status / commit graph | |

In its diff windows, select lines and press `s` (stage or squash), `u`
(unstage), `x` (discard), or in jj `S` (split) and `m` (move). `<leader>s`,
`<leader>u` and `<leader>x` do the same for the hunk under the cursor. Inside a
changed block the whole hunk moves; inside a block of added or removed lines,
only the lines you selected do. In the commit editor, `:w` or `<C-s>` commits,
`q` cancels and keeps a draft, and `<C-a>` switches to amend.

In the diff panel (`?` shows them all):

| Key | Does |
| --- | --- |
| `<CR>` `o` `l` | open file / fold folder |
| `h` | fold folder |
| `<Tab>` `<S-Tab>` | next / previous file |
| `p` | pick what to compare |
| `m` | merge base ⇄ direct diff |
| `]r` `[r` | step to newer / older commit |
| `<BS>` | back to the whole range (or out of history) |
| `H` | history of this file (this branch; `W` for all of it) |
| `L` | the commit graph |
| `O` | open the whole commit (from history) |
| `zM` `zR` | fold / unfold all |
| `i` | tree or flat list |
| `gf` | edit the file in your previous tab |
| `y` | copy path |
| `R` | refresh |
| `q` | close |

In the commit graph (`:RiftLog`, `?` shows them all):

| Key | Does |
| --- | --- |
| `<CR>` `o` | open the commit's diff (or the file under the cursor in the preview) |
| `e` | edit this commit |
| `C` `A` | finish / abort the edit |
| `d` | reword (git) or describe (jj) it |
| `s` | squash it into its parent, keeping the parent's message |
| `x` | drop (git) or abandon (jj) it, after asking |
| `r` | rebase it and what's above it onto a branch you pick |
| `b` | git: new branch here · jj: set a bookmark here |
| `S` | jj: split it (makes it `@` and opens the status view) |
| `P` | the reorder plan for the whole branch |
| `n` | jj: new change on top of this one |
| `u` | undo: jj's last operation (a whole plan at once), or git's last change to the branch from its reflog, after asking |
| `J` `K` | next / previous commit |
| `W` | this branch ⇄ all history |
| `/` | show a revset or range instead |
| `.` | menu of actions |
| `y` | copy the commit id |

The reorder plan lists the branch newest first, like the graph. Move lines
(`dd` `p`, or `<C-j>` `<C-k>`), start a line with `pick`, `drop` or `fixup`
(`gp` `gd` `gf`), and `:w` applies it in one step: one interactive rebase in
git, or a few jj operations that `u` undoes together. `fixup` folds a commit
into the one below it and keeps that one's message; a deleted line is dropped.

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
  scope = "branch",      -- "branch" (since the merge base with trunk) | "all"
  scope_fallback = 50,   -- commits shown when there's no trunk to scope to
  log_limit = 300,       -- used when widened to all history
  history_limit = 500,
  max_file_size = 4 * 1024 * 1024,
  keymaps = {
    panel = { ["<CR>"] = "select", q = "close" --[[ … ]] },
    status = { s = "stage", c = "commit" --[[ … ]] },
    status_diff = { ["x s"] = "stage", ["n <leader>s"] = "stage" --[[ "<mode> <lhs>" ]] },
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

The rest of the lazygit replacement: branches and remotes (push, fetch, pull),
stash and the jj op log, and conflict resolution.
