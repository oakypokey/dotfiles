# Neovim workspace multiplexer: phase 0

## Existing configuration

- Neovim 0.12.2 and tmux 3.6b are installed locally. The config uses native `vim.pack` through zpack, native LSP, Snacks, Overseer, Neotest, DAP, Gitsigns, and Lazygit.
- Claude Code and OpenCode are lazy integrations selected by `plugins.integrations.ai_switch`. Claude currently uses a Snacks terminal. This setup belongs in a child, not the parent.
- WezTerm uses `Ctrl-Shift-w` as its leader and `Ctrl-Shift-h/j/k/l` for pane movement. Neovim already maps `<Esc><Esc>` in terminal mode. The proof of concept uses `<C-g><C-g>` to focus the parent sidebar.
- No tmux configuration is tracked in this repository. The proof of concept uses a separate tmux server socket and changes no ordinary tmux sessions.

## Feasibility and observed results

The phase 0 code branches before the existing plugin setup when `NVIM_ROLE=parent`. The parent uses a native scratch sidebar and a terminal viewport. Each registered directory gets a deterministic tmux session and a separate child Neovim with a Unix RPC socket. The tmux session stores its workspace path as a user option, so a new parent discovers it without a second registry. Child and standalone startup follow the original config path.

`sh tests/workspace_poc.sh` uses a temporary Git repository and worktrees, a private socket directory, isolated XDG paths, and a unique tmux server. It verifies independent child PIDs and working directories, RPC access, an unsaved child buffer surviving switches and parent exit, one live viewport attachment, tmux pane resizing, new and existing branch worktree creation, rejection of invalid branches and occupied paths, and reattachment by a second parent. The test cleans up only its own tmux server and temporary directories. The local run passed on Neovim 0.12.2 and tmux 3.6b.

The code clears an outer `TMUX` variable before the viewport attachment. This is needed when the parent runs inside tmux; an interactive nested tmux check remains to be done. The test is headless, so it does not establish keyboard routing, mouse behavior, clipboard/OSC 52 propagation, color fidelity, or terminal focus behavior in WezTerm. The current RPC health probe and status command use synchronous requests; phase 1 needs bounded asynchronous health checks and connection recovery. If a child quits, its tmux session disappears, so phase 1 also needs a persisted workspace definition separate from runtime state.

Claude Code 2.1.185 is installed, and its CLI supports `--ide`. The existing `claudecode.nvim` integration has a `none` terminal provider that keeps its IDE server while allowing the CLI to run in tmux. Correct IDE targeting with two live child instances has **not** been demonstrated yet. Do not assume Claude's IDE autodiscovery chooses the right child.

Relevant documentation: [Neovim RPC and `--listen`](https://neovim.io/doc/user/starting.html#--listen), [Neovim terminal API](https://neovim.io/doc/user/terminal.html), [tmux manual](https://github.com/tmux/tmux/blob/3.6/tmux.1), [claudecode.nvim terminal providers](https://github.com/coder/claudecode.nvim/blob/main/README.md#terminal-providers), [Claude Code hooks](https://code.claude.com/docs/en/hooks).

## Run it

After applying this branch with chezmoi:

```sh
NVIM_ROLE=parent nvim
```

The parent keeps a 28-column sidebar on the left and the child viewport on the right. Press `<C-g><C-b>` from either pane to fold the sidebar into a three-column rail or expand it again. The `›` button in the rail reopens the sidebar when clicked. Clicking the child viewport focuses it and enters terminal input mode. Git worktrees appear under their shared repository; ordinary directories appear under their parent directory. In the sidebar, press `a` and enter an existing directory, or run `:WorkspacePocAdd /path/to/repo`. Move to a Git project or workspace and press `w` to create a worktree. Choose a new branch from that workspace's `HEAD` or an existing local branch, then accept or edit the suggested sibling path. New worktrees start at a commit and do not copy unsaved or uncommitted changes. The target path must not already exist; Git also refuses to check out a branch in two worktrees. A successful creation starts and focuses a new child. Click a workspace or press Enter on it to attach and focus the child. Click a project or press Enter on it to collapse or expand it. Press `r` to refresh, and `<C-g><C-g>` from the viewport to return to the sidebar. In a child, the Snacks file explorer opens on the right. `:WorkspacePocStatus` queries the active child's PID, cwd, file, and modified flag through RPC. The ordinary tmux server is untouched. A managed session can also be opened directly with `tmux -L nvim-workspaces-poc attach -t ws-<id>`.

To run the branch before applying it, start Neovim with this repository's config on the runtime path:

```sh
NVIM_ROLE=parent nvim --cmd "set rtp^=$PWD/dot_config/nvim" -u "$PWD/dot_config/nvim/init.lua"
```

This is a proof of concept. It has no persistent registry, stop/delete commands, agent lifecycle management, or Git review UI. Worktree removal and branch deletion are separate future operations. Exiting the parent leaves children running. Closing a child ends its tmux session. Do not use `tmux kill-server` on the dedicated server if you need its children to keep running.

## Proposed next steps

1. Interactively validate keyboard escape, nested tmux, clipboard, focus, and color in WezTerm. If the terminal viewport is unreliable, compare a WezTerm pane approach before building more UI.
2. Add a small persisted registry for workspace identity and intended path, while deriving process state from tmux and Git state from Git. Reconcile missing sessions and stale sockets. Keep parent and child role separation.
3. Build the phase 1 manager around explicit register, start, switch, and stop operations, with safe process controls and async RPC health checks. Keep the native sidebar initially.
4. Expand native Git worktree discovery and registration, then add separate worktree removal and branch deletion operations.
5. Test two Claude CLI processes against two children. Use the child-side `claudecode.nvim` server with externally managed terminals, then add hooks for status. Only after this validation should the existing child LSP/agent layout be adjusted.
