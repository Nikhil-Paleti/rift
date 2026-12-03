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
  rebase that stops there, with `C` to finish and `A` to abort). `c` cherry-picks
  a commit from another branch onto yours.
- A branches view (`3`, or `:RiftBranches`): your branches (jj bookmarks), the
  remote branches they track and trunk, with how far each is ahead or behind;
  checkout, new, rename, delete, track, search, and push / fetch / pull menus
  whose output lands in a pane beside it. Every other remote branch loads only
  when you ask, so a remote with tens of thousands of branches stays fast.
- Stashes for git and the operation log for jj (`4`, or `:RiftStash`): apply,
  pop and drop a stash, or restore the repo to any jj operation.
- Conflicts open in three panes: ours, the result (your file, editable) and
  theirs. `co` `ct` `cb` `c0` take a side per conflict, `]x` moves on, `gr` marks
  the file resolved, and resolving the last one continues a git rebase. jj
  conflicts work the same, on `@` or any conflicted change (`X` in the graph).
- A reorder plan (`P` in the graph): the branch as a todo list with pick,
  reword, edit, squash, fixup and drop, a live preview of the history it makes,
  and one `:w` to apply it (one rebase in git, one undoable go in jj).
- `1` `2` `3` `4` move between status, graph, branches and stash from any of them.
- A `rift` shell command opens Neovim straight into any view, like `lazygit` does.
- Everything runs async through `vim.system`, so big repos never block the editor.
  Push and fetch run in the background with a spinner.
- Colors come from your colorscheme (`Added`, `Removed`, `Diff*`, `Directory`, …).

## Install

lazy.nvim:

```lua
{
  "Nikhil-Paleti/rift",
  cmd = { "Rift", "RiftPick", "RiftHistory", "RiftLog", "RiftBranches", "RiftStash", "RiftClose" },
  opts = {},
  keys = {
    { "<leader>gs", "<cmd>Rift<cr>", desc = "Status" },
    { "<leader>gD", "<cmd>RiftPick<cr>", desc = "Diff: pick what to compare" },
    { "<leader>gh", "<cmd>RiftHistory<cr>", desc = "File history" },
    { "<leader>gl", "<cmd>RiftLog<cr>", desc = "Commit graph of this branch" },
    { "<leader>gb", "<cmd>RiftBranches<cr>", desc = "Branches, push and fetch" },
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
| `:RiftBranches` | branches (jj: bookmarks) and remotes: push, fetch, pull |
| `:RiftStash` | stashes (git) or the operation log (jj) |
| `:RiftPR [n\|list]` | review a GitHub pull request, or pick one from a list: `mine` (the default), `closed`, `review` or `all` |
| `:RiftIssues [n\|list]` | read a GitHub issue, or pick one from a list: `mine` (the default), `closed`, `assigned`, `all` or `all-closed` |
| `:RiftClose` | close the rift tab |

An omitted side means the working copy. `...` diffs from the merge base, `..`
is a direct diff.

## The `rift` command

`bin/rift` opens Neovim straight into rift from your shell, so it can take
lazygit's place in a terminal or a tmux binding. Put it on your PATH:

```sh
ln -s ~/.local/share/nvim/lazy/rift/bin/rift ~/.local/bin/rift   # lazy.nvim's copy
```

| Shell | Opens |
| --- | --- |
| `rift` | the status view |
| `rift log [revs]` | the commit graph (or a revset / range) |
| `rift branches` | branches and remotes |
| `rift stash` | stashes (git) or the op log (jj) |
| `rift pick` | the picker |
| `rift history [file]` | a file's history |
| `rift main...` / `rift @-` / `rift A..B` | a diff of that revision or range |
| `rift -C ~/src/repo log` | run in another directory |

It uses your own Neovim config, so rift loads wherever your plugin manager put
it, and falls back to the repo the script lives in. Closing the last rift view
quits Neovim. `RIFT_NVIM` picks the editor command, and anything after `--`
goes to `nvim` as is.

## Keys

In the status view (`:Rift`, `?` shows them all). A bar along the bottom, just
above Neovim's statusline, shows the main keys for the window you're in: the
panel's, the line and hunk keys in a diff, or what marked files will do.

| Key | git | jj |
| --- | --- | --- |
| `s` | stage the file or section | squash it into `@-` |
| `u` | unstage | undo the last operation |
| `S` | stage everything | split into a new change before `@` |
| `U` | unstage everything | |
| `m` | | move into another change on the branch: below `@`, or above it (a later change built on `@`, like the next PR in a stack; it warns first when a change in between touches the same files) |
| `x` | discard (asks first) | restore it (asks first, `u` undoes) |
| `c` | commit (everything tracked when nothing is staged) | describe `@` and start a new change |
| `a` | amend HEAD | |
| `d` | reword HEAD | describe `@` |
| `n` | | new change on top of `@` |
| `C` `A` | finish / abort an edit started from the graph | |
| `z` | stash everything, untracked files too | |
| `P` | push menu (with fetch and pull) | push menu (with fetch) |
| `F` | fetch and pull menu | fetch |
| `co` `ct` `cb` `c0` | on a conflicted file: take ours, theirs, both or neither | take side #1, side #2, both or neither |
| `]x` `[x` | next / previous conflict, then the next conflicted file | same |
| `gr` | mark the file resolved (`git add`); the last one continues a rebase | check jj sees it resolved (it saves the file) |
| `<CR>` on a section | fold / unfold it | |
| `1` `2` `3` `4` | status / graph / branches / stash | status / graph / bookmarks / op log |

In its diff windows, select lines and press `s` (stage or squash), `u`
(unstage), `x` (discard), or in jj `S` (split) and `m` (move). `<leader>s`,
`<leader>u` and `<leader>x` do the same for the hunk under the cursor. Inside a
changed block the whole hunk moves; inside a block of added or removed lines,
only the lines you selected do. In the panel, `t` marks the file under the
cursor (on a section header, all its files; again unmarks) and moves down, and
`T` clears the marks. With files marked, the same keys act on all of them: `s`
`u` `x` in git, `s` `S` `m` `x` in jj, so `t` on the first file, `t` on the
fifth, then `S` splits just those two into a new change. `V` over a run of
files works too, with those keys or with `t` to mark the run. Marks clear once
an action uses them. In the commit editor, `:w` or `<C-s>` commits,
`q` cancels and keeps a draft, and `<C-a>` switches to amend.

A conflicted file opens in three panes: ours on the left, the result in the
middle (your real file, so you can also just edit it), theirs on the right.
Both side panes are worked out from the markers, so everything but the
conflicts folds away and a conflict you settle stops being highlighted.
`co` `ct` `cb` `c0` work in the result pane or from the panel and act on the
conflict the result pane's cursor is on. The panel has them (and `]x` `[x`
`gr`, and `?` lists them) only while a file is conflicted, so `c` commits
without waiting for a second key the rest of the time. git's merge, diff3 and zdiff3 markers
and jj's diff, snapshot and git markers are all understood.

In jj, a conflict can sit on any change. `X` on a conflicted commit in the
graph starts a new change on top of it and opens the status view there; fix
the files, `gr`, then `s` squashes the fix into the conflicted change.

In the branches view (`:RiftBranches` or `3`):

| Key | git | jj |
| --- | --- | --- |
| `<CR>` | switch to it (a remote branch gets a tracking local one; asks to carry uncommitted changes over when they'd clash) | `jj new` on it; the output pane logs it with the new change id (`@ is now kxqpmzlu`) |
| `e` | switch to it | `jj edit` it |
| `n` | new branch from the one under the cursor, and switch | new bookmark at `@` (`@-` when `@` is empty) |
| `R` | rename | rename |
| `D` | delete (asks; asks again if unmerged); on a remote branch, deletes it on the remote | delete (the next push deletes it on the remote) |
| `t` | set or unset the upstream; on a remote branch, make a local one that tracks it | track / untrack the remote bookmark |
| `P` | push menu: push, force with lease (asks first), push to a new remote branch, another remote | push menu: push the bookmark (tracking it first when new), every tracked bookmark, or this change as `push-…` |
| `f` | fetch just this branch (`git fetch <remote> <branch>`); on a local branch, its upstream | `jj git fetch -b <bookmark>`; on a local bookmark, its remote bookmark |
| `F` | fetch menu: `F` fetches trunk and the branches you track, `a` everything (slow on a big remote), `n` refreshes the remote branch names with `git ls-remote` (no commits) and drops deleted ones; pull rebasing, pull fast-forward only | same: `F` trunk and tracked bookmarks, `b` only the current bookmark (the one the push menu names), `a` `jj git fetch --all-remotes` (names only: `W`; jj has no pull) |
| `d` | diff your work against it from the merge base | same |
| `c` | its commits you don't have (`HEAD..branch`) in the graph, where `c` cherry-picks one and `V` `c` several | the same with `::bookmark ~ ::@` |
| `O` | go to the output pane; `<CR>` there shows a command's full output | same |
| `W` | show all remote branches, by name only (or `<CR>` on **Show all remote**); again for just yours. Branches the last names refresh (`F` then `n`) saw but you haven't fetched show in a lighter color; `f` fetches one. A fetched remote branch gets `↓` when the refresh saw a commit you don't have | two sections: **Bookmarks** (yours; each row shows its sync with origin: `✓`, `↑1`, `↓2`, `↑1 ↓2`, `local`, `untracked`, `deleted`; a long name loses its middle so the columns line up) and **On origin** (origin's bookmarks you have no bookmark for, without the `@origin`, with how many are fetched in the title, fetched ones first, names only ones lighter, `↓` when origin moved since you fetched it). `W` asks the remote for every name again. `f` fetches one and leaves it on origin's side; `t` makes it yours (fetching first). Every row shows its change id |
| `/` | search the list; once all remote branches show, every one of them; `<Esc>` clears | same |
| `u` `y` `<Tab>` | undo, copy the name, fold a section | same |

The list runs across the top. Under it is the output log, with the selected
branch's latest commits to its left when the window is 120 columns or wider
(`O` jumps to the log). The output log has one line per push, fetch or pull with a spinner while it runs and
a short result (`updated`, `rejected, fetch first`, `3 refs updated`), how long
it took, and under it the command that ran (`$ jj git fetch -b exact:develop
--remote exact:origin`). `<CR>` shows the full output, headed by the exact command
line with every flag and environment variable rift adds, ready to paste.

In the stash view (`:RiftStash` or `4`): `<CR>` opens the stash in the diff
view, `a` applies it, `p` pops it, `D` drops it after asking, `z` stashes your
changes and `Z` only the staged ones. In jj the same view is the op log: the
right pane shows what each operation changed, `r` restores the repo to it
(after asking; later operations stay, so `u` undoes the restore) and `u` undoes
the last one.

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
| `2` | the commit graph |
| `O` | open the whole commit (from history) |
| `zM` `zR` | fold / unfold all |
| `i` | tree or flat list |
| `gf` | edit the file in your previous tab |
| `y` | copy path |
| `R` | refresh |
| `<leader>b` | hide the panel (the same key in the diff shows it again) |
| `q` | close |

In the commit graph (`:RiftLog`, `?` shows them all):

| Key | Does |
| --- | --- |
| `<CR>` `o` | open the commit's diff (or the file under the cursor in the preview) |
| `e` | edit this commit |
| `C` `A` | finish / abort the edit |
| `d` `w` | reword (git) or describe (jj) it |
| `s` | squash it into its parent, keeping the parent's message |
| `x` | drop (git) or abandon (jj) it, after asking |
| `r` | rebase it and what's above it onto a branch you pick |
| `c` | cherry-pick it: git onto `HEAD`, jj under `@` with `jj duplicate`. Select lines first (`V`) to pick several, oldest first. Conflicts stop like a rebase (`C` finishes, `A` aborts); `u` undoes the whole pick |
| `b` | git: new branch here · jj: set a bookmark here |
| `S` | jj: split it (makes it `@` and opens the status view) |
| `P` | the reorder plan for the whole branch, starting on this commit |
| `p` | jj: pick commits in right after this one (`jj duplicate … --insert-after`). Type a hash for one commit (a full hash you don't have yet is fetched from the remote first, so a hash someone sends you is enough), a bookmark for every commit on it that isn't on trunk or already below, in order, or any revset. git: cherry-picks onto `HEAD` (`p` on the `HEAD` commit): a hash, or a branch for its commits `HEAD` doesn't have |
| `n` | jj: new change on top of this one (a branch off it; what's above stays put) |
| `N` | jj: new change right after this one, inside the chain: what was above it moves onto the new change (`jj new --insert-after`) |
| `X` | jj: resolve this commit's conflicts in a new change on top |
| `u` | undo: jj's last operation (a whole plan at once), or git's last change to the branch from its reflog, after asking |
| `J` `K` | next / previous commit |
| `W` | this branch ⇄ all history |
| `/` | show a revset or range instead |
| `.` | menu of actions |
| `y` | copy the commit id |

`r` is always rebase. Reword lives on `d` (jj's word, describe) and on `w`, so
neither steals the other's key.

The reorder plan lists the branch newest first, like the graph, with a preview
of the resulting history beside it that updates as you type. Move lines (`J`
`K`, `<C-j>` `<C-k>`, or `dd` `p`) and start each with a verb, or set it with
`gp` `gr` `ge` `gs` `gf` `gd`:

| Verb | Does |
| --- | --- |
| `pick` | keep the commit |
| `reword` | new message: edit the subject right on its line (the body stays), or leave it and an editor opens for the whole message on `:w` |
| `edit` | git: the rebase stops there, `C` carries on · jj: the change becomes `@` (one per plan) |
| `squash` | fold into the commit below, joining both messages |
| `fixup` | fold into the commit below, keeping its message |
| `drop` | remove it (deleting the line does the same) |

`:w` applies it in one step: one interactive rebase in git, or a few jj
operations that `u` undoes together.

In the diff windows: `<Tab>`, `<S-Tab>`, `]r`, `[r`, `<leader>e` (focus panel),
`<leader>b` (show / hide panel), `<leader>p` (pick), `?` (help; Vim's backward
search there while rift is open, `/` then `N` instead). Your own
buffer-local mappings on those keys come back when rift closes.

## PR review

`:RiftPR` lists pull requests, opening on your own open ones. `<Tab>` /
`<S-Tab>` switch between **Mine open**, **Mine closed** (merged and closed),
**Review requests** (asked of you by name) and **All open**; `:RiftPR mine`,
`closed`, `review` or `all` opens straight on one. In the snacks picker the
switch happens in place, and each view loads once while it's open. Each view is one
GitHub search, most recently updated first and capped at `pr.limit` (50), so
it stays quick in a monorepo with thousands of PRs. Typing filters the rows
shown; `<C-s>` sends what you typed to GitHub as a search across every PR
(GitHub's filters work: `author:alice`, `is:merged`, `label:bug`), and a bare
number like `#123` opens that PR. Pick one and it opens in
the compare view against its base, with review threads drawn under their
lines. It works in git repos and colocated jj repos.

It talks to GitHub through the [GitHub CLI](https://cli.github.com) (`gh`), so
there's nothing new to sign in to. The server comes from the repo's own remote,
so a GitHub Enterprise repo only ever talks to its own host. Sign `gh` in to
that host once:

```sh
gh auth login --hostname github.example.com   # your company's GitHub host
```

In the diff windows of a PR:

| Key | Does |
| --- | --- |
| `c` | comment on the line, or on the selected lines in visual mode |
| `r` | reply to the thread on this line |
| `R` | resolve the thread (again to reopen it) |
| `]t` `[t` | next / previous open thread, across files |
| `S` | submit the review: approve, request changes or comment |
| `C` | the PR's conversation (below) |
| `2` | the graph of this PR's whole stack (trunk up to its branch, and what's built on it), any PR: your own branch is a bookmark already; someone else's is fetched first (just that branch, untracked); a merged or forked one comes from GitHub's copy of the PR head |

In the panel: `]t` `[t`, `S`, `C`, `gx` (open the PR in the browser) and `R`
(fetch new commits and comments). `?` lists them all.

`C` opens the PR's conversation: the description, comments on the PR itself
and review summaries (approved, changes requested), oldest first. There:

| Key | Does |
| --- | --- |
| `c` | comment on the PR |
| `r` | reply, quoting the comment under the cursor |
| `]]` `[[` | next / previous comment |
| `S` | submit a review |
| `R` | fetch new comments |
| `q` | close |

New comments stay pending until you submit, and go with the review in one go.
GitHub only takes comments on changed lines and the 3 lines around them.
Threads use `]t` because `]c` stays Vim's next hunk.

## Issues

`:RiftIssues` lists GitHub issues the same way `:RiftPR` lists PRs, opening on
your own open ones. `<Tab>` / `<S-Tab>` switch between **Mine open**, **Mine
closed**, **Assigned to me**, **All open** and **All closed** (`:RiftIssues
mine`, `closed`, `assigned`, `all` or `all-closed` opens straight on one); each is one
GitHub search capped at `pr.limit`. `<C-s>` searches every issue on GitHub for
what you typed, and `#123` opens that issue. It uses `gh` on the repo's own
host, like PR review.

Picking one opens it in a window: the description and its comments, oldest
first. There:

| Key | Does |
| --- | --- |
| `c` | comment on the issue |
| `r` | reply, quoting the comment under the cursor |
| `x` | close as completed or not planned (it asks which), or reopen a closed one |
| `]]` `[[` | next / previous comment |
| `R` | fetch the issue again |
| `gx` | open it on GitHub |
| `?` | the keys |
| `q` | close |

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
  pr = { gh = "gh", remote = nil, limit = 50 },  -- gh binary; remote to fetch PRs from (default: the one gh uses); most PRs or issues per list
  keymaps = {
    panel = { ["<CR>"] = "select", q = "close" --[[ … ]] },
    status = { s = "stage", c = "commit" --[[ … ]] },
    status_diff = { ["x s"] = "stage", ["n <leader>s"] = "stage" --[[ "<mode> <lhs>" ]] },
    conflict = { co = "ours", ct = "theirs", ["]x"] = "next_conflict", gr = "mark_resolved" --[[ … ]] },
    log = { e = "edit", P = "plan" --[[ … ]] },
    branches = { ["<CR>"] = "checkout", P = "push" --[[ … ]] },
    shelf = { a = "apply", r = "restore" --[[ … ]] },
    diff = { ["<Tab>"] = "next_file" --[[ … ]] },
    pr = { ["]t"] = "next_thread", S = "submit", gx = "browse" --[[ … ]] },
    pr_diff = { ["n c"] = "comment", ["x c"] = "comment", ["n R"] = "resolve" --[[ … ]] },
    pr_conversation = { c = "comment", r = "reply", q = "close" --[[ … ]] },
    issue = { c = "comment", r = "reply", x = "state", q = "close" --[[ … ]] },
  },
})
```

Set any key to `false` to unmap it. Highlight groups are all `Rift*` and link
to standard groups by default, so you can override any of them.

## Tests

```sh
./tests/run.sh            # needs git; jj tests run when jj is installed
./tests/run.sh history    # only tests whose name contains "history"
selene lua plugin         # lint (selene.toml, vim.yml)
```

The tests build real temporary git and jj repos and drive rift headlessly.

CI runs the whole suite on Ubuntu on every push and pull request, with
stable Neovim and the latest jj, and fails if any test is skipped. It also
lints with [selene](https://github.com/Kampfkarren/selene).

## Status

Everything in the lazygit-replacement design is built: status, staging and
the commit editor, the graph with commit actions, the reorder plan with every
verb and its preview, branches with push, fetch and pull, stashes and the jj
op log, conflict resolution, and the `rift` shell command.
