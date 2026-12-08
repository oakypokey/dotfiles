# Neovim workspace multiplexer: phase 0

## Existing configuration

- Neovim 0.12.2 and tmux 3.6b are installed locally. The config uses native `vim.pack` through zpack, native LSP, Snacks, Overseer, Neotest, DAP, Gitsigns, and Lazygit.
- Claude Code and OpenCode are lazy integrations selected by `plugins.integrations.ai_switch`. Claude currently uses a Snacks terminal. This setup belongs in a child, not the parent.
- WezTerm uses `Ctrl-Shift-w` as its leader and `Ctrl-Shift-h/j/k/l` for pane movement. Neovim already maps `<Esc><Esc>` in terminal mode. The proof of concept uses `<C-g><C-g>` to focus the parent sidebar.
- No tmux configuration is tracked in this repository. The proof of concept uses a separate tmux server socket and changes no ordinary tmux sessions.

## Feasibility and observed results

The phase 0 code branches before the existing plugin setup when `NVIM_ROLE=parent`. The parent uses a native scratch sidebar and a terminal viewport. Each registered directory gets a deterministic tmux session and a separate child Neovim with a Unix RPC socket. The tmux session stores its workspace path as a user option, so a new parent discovers it without a second registry. Child and standalone startup follow the original config path.

`sh tests/workspace_poc.sh` uses a temporary Git repository and worktrees, a private socket directory, isolated XDG paths, and a unique tmux server. It verifies independent child PIDs and working directories, RPC access, an unsaved child buffer surviving switches and parent exit, one live viewport attachment, tmux pane resizing, worktree creation, and reattachment by a second parent. Fake agents check two independent sessions of the same provider, working and permission indicators, a nested subagent row, the folded rail, and status recovery after parent restart. `python3 -m unittest tests/test_workspace_agent.py` checks atomic concurrent updates, stale runs, Claude/Codex subagent hooks, OpenCode child session events, and prompt-content exclusion. The tests clean up only their own tmux server and temporary directories.

The code clears an outer `TMUX` variable before the viewport attachment. This is needed when the parent runs inside tmux; an interactive nested tmux check remains to be done. The test is headless, so it does not establish keyboard routing, mouse behavior, clipboard/OSC 52 propagation, color fidelity, or terminal focus behavior in WezTerm. The current RPC health probe and status command use synchronous requests; phase 1 needs bounded asynchronous health checks and connection recovery. If a child quits, its tmux session disappears, so phase 1 also needs a persisted workspace definition separate from runtime state.

Claude Code 2.1.185 is installed, and its CLI supports `--ide`. The existing `claudecode.nvim` integration has a `none` terminal provider that keeps its IDE server while allowing the CLI to run in tmux. Correct IDE targeting with two live child instances has **not** been demonstrated yet. Do not assume Claude's IDE autodiscovery chooses the right child.

Relevant documentation: [Neovim RPC and `--listen`](https://neovim.io/doc/user/starting.html#--listen), [Neovim terminal API](https://neovim.io/doc/user/terminal.html), [tmux manual](https://github.com/tmux/tmux/blob/3.6/tmux.1), [Codex hooks](https://learn.chatgpt.com/docs/hooks), [claudecode.nvim terminal providers](https://github.com/coder/claudecode.nvim/blob/main/README.md#terminal-providers), [Claude Code hooks](https://code.claude.com/docs/en/hooks), [OpenCode plugins](https://opencode.ai/docs/plugins/).

## Run it

From this branch checkout, apply its Neovim files and start the parent:

```sh
chezmoi --source "$PWD" apply --parent-dirs ~/.config/nvim
NVIM_ROLE=parent nvim
```

The default chezmoi source is a separate `main` checkout under `~/.local/share/chezmoi`. While testing this branch, include `--source "$PWD"` when applying updates; a plain `chezmoi apply` can restore the older main configuration. Existing child processes keep their loaded mappings until reloaded or restarted. Restarting the parent leaves the child tmux sessions running.

The parent keeps a 28-column sidebar on the left and the child viewport on the right. Press `<C-g><C-b>` from either pane to fold the sidebar into a three-column rail or expand it again. The `›` button in the rail reopens the sidebar when clicked. Clicking the child viewport focuses it and enters terminal input mode. Clicking the sidebar focuses the parent; clicking a workspace, Editor, or agent row also opens that view. Git worktrees appear under their shared repository; ordinary directories appear under their parent directory. In the sidebar, press `a` and enter an existing directory, or run `:WorkspacePocAdd /path/to/repo`. Move to a Git project or workspace and press `w` to create a worktree. Choose a new branch from that workspace's `HEAD` or an existing local branch, then accept or edit the suggested sibling path. New worktrees start at a commit and do not copy unsaved or uncommitted changes. The target path must not already exist; Git also refuses to check out a branch in two worktrees. A successful creation starts and focuses a new child. Click a workspace or press Enter on it to attach its child editor, including when another project is currently open. Click a project or press Enter on it to collapse or expand it. Press `r` to refresh, and `<C-g><C-g>` from the viewport to return to the sidebar. In a child, the Snacks file explorer opens on the right. `:WorkspacePocStatus` queries the active child's PID, cwd, file, and modified flag through RPC. The ordinary tmux server is untouched. A managed session can also be opened directly with `tmux -L nvim-workspaces-poc attach -t ws-<id>`.

The sidebar uses a compact key legend, theme-linked highlights, a visible cursor row, and project/workspace/agent counts. Long names end with an ellipsis instead of spilling into the viewport. Agent states use the existing Neovim diagnostic colours, so the parent does not need a theme plugin.

In the child viewport, `:` opens the parent's normal Ex command line. In the parent, type `::` followed by a command and press Enter (for example, `::write`) to run it in the active child Neovim; the child's editor tmux window becomes visible. Other parent commands and searches behave normally. To type a literal colon in the child editor or agent terminal, press `<C-g>:`. This escape is needed in child insert mode too, because the parent terminal receives keys before the child does.

In a child or standalone Neovim, `<Space>tad`, `<Space>tao`, and `<Space>tac` select Claude, OpenCode, and Codex. The agent group appears under `<Space>ta` in WhichKey. Selecting Codex maps `<C-.>` to its Snacks terminal on the right. Switching integrations changes the active Neovim keymaps without stopping an agent that is already running. Codex launched inside a managed child reports to the same parent sidebar as a tmux agent; clicking its agent row focuses that child terminal.

With a workspace or project selected in the parent, press `A` to choose Claude, Codex, or OpenCode. Each use creates another agent session in a separate tmux window, including multiple sessions of the same provider. `:WorkspacePocAgent codex` starts one directly. Each row shows a short session ID; click a row to switch to its project and focus that exact agent. Each workspace has a clickable Editor row; clicking the workspace itself or pressing `e` also returns to its child editor. Press `<C-g><C-g>` to return to the parent sidebar. Agents run in the workspace directory and persist when another workspace is visible or the parent exits. The workspace manager owns worktree creation. Codex's command hooks require review and trust in its `/hooks` interface on first launch; the CLI does not silently approve them. CLI configuration validation passed for Codex and Claude, but their interactive sessions have not yet been exercised in the integration test.

Agent rows show `◉ working`, `! permission`, `✓ turn done`, or `× error/disconnected`. Spawned subagents appear beneath their parent agent; OpenCode's linked child sessions can also show deeper nesting. Clicking a subagent focuses its parent terminal. The folded sidebar displays `›!` or `›✓` for attention. The parent sends Neovim notifications for root-agent status changes. A completed turn means generation stopped, not that the development task is complete. Codex and Claude use structured subagent hooks. OpenCode loads a small event plugin through per-process inline configuration; its `session.created` events include parent session IDs. The OpenCode event adapter passed isolated tests, but loading it in an interactive OpenCode session remains to be validated. Each agent writes a small atomic JSON state file in the private workspace socket directory, and the parent reconciles it with tmux windows. State stores IDs, statuses, timestamps, and process metadata; prompt and response contents are discarded.

Other terminal agents can register a provider with `require('workspace_poc').register_agent_provider(name, { command = function(context) return { executable, ... } end })`. An optional `env(context)` can supply per-process environment variables. `context` has the workspace, Python executable and event script path. The launcher exports `NVIM_WORKSPACE_AGENT_STATE`, `NVIM_WORKSPACE_AGENT_RUN_ID`, `NVIM_WORKSPACE_AGENT_ID`, and `NVIM_WORKSPACE_AGENT_PROVIDER`. Providers can send `python3 <context.script> emit working` or adapt lifecycle hooks to `python3 <context.script> hook`. Subagent start/stop events with `agent_id`, `agent_type`, and optional `parent_agent_id` populate the tree. The generic launcher and sidebar need no provider-specific changes.

To run the branch without applying it, start Neovim with this repository's config on the runtime path. New children inherit that same branch config:

```sh
NVIM_ROLE=parent nvim --cmd "set rtp^=$PWD/dot_config/nvim" -u "$PWD/dot_config/nvim/init.lua"
```

This is a proof of concept. It has no persistent workspace registry, stop/delete commands, or Git review UI. Worktree removal and branch deletion are separate future operations. Exiting the parent leaves children and agents running. Closing a child ends its tmux session, including that workspace's agents. Do not use `tmux kill-server` on the dedicated server if you need its children to keep running.

## Proposed next steps

1. Interactively validate keyboard escape, nested tmux, clipboard, focus, and color in WezTerm. If the terminal viewport is unreliable, compare a WezTerm pane approach before building more UI.
2. Add a small persisted registry for workspace identity and intended path, while deriving process state from tmux and Git state from Git. Reconcile missing sessions and stale sockets. Keep parent and child role separation.
3. Build the phase 1 manager around explicit register, start, switch, and stop operations, with safe process controls and async RPC health checks. Keep the native sidebar initially.
4. Expand native Git worktree discovery and registration, then add separate worktree removal and branch deletion operations.
5. Interactively verify Codex hook trust, lifecycle reporting, and two concurrent Codex sessions. Then test two Claude CLI processes against two children, with the child-side `claudecode.nvim` server and externally managed terminals. Only after this validation should the existing child LSP/agent layout be adjusted.
