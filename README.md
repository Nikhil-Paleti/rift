<img src="logo.svg" width="96" alt="rift" />

# rift

See, stage and commit your changes without leaving Neovim, in git and jj. It also has a commit
graph, branches, stashes, conflicts and GitHub PRs, and it stays fast in a big monorepo.

```lua
{ "Nikhil-Paleti/rift" }
```

- `:Rift` shows your changes, to stage (jj: squash or split) and commit
- `:Rift main...` diffs your branch against `main`, and takes any revision or range
- `:RiftLog` is the commit graph: edit, reorder, squash and cherry-pick commits
- `:RiftBranches` switches, pushes and fetches branches
- `:RiftStash` lists stashes (jj: the operation log)
- `:RiftPR` and `:RiftIssues` open GitHub PRs and issues

Press `?` in any of them for the keys. `:help rift` has every key and option, and the `rift` shell
command.

Needs Neovim 0.10+, git or jj, and [`gh`](https://cli.github.com) for PRs and issues.
Tests: `sh tests/run.sh`
