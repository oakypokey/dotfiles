#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
config="$repo_root/dot_config/nvim"
test_root=$(mktemp -d /tmp/workspace-poc.XXXXXX)
socket_name="workspace-poc-test-$$"
lifecycle_socket_name="$socket_name-lifecycle"
trap 'tmux -L "$socket_name" kill-server >/dev/null 2>&1 || :; tmux -L "$lifecycle_socket_name" kill-server >/dev/null 2>&1 || :; rm -rf "$test_root"' EXIT HUP INT TERM

mkdir -p "$test_root/one space" "$test_root/other project" "$test_root/sockets" "$test_root/config" "$test_root/data" "$test_root/state" "$test_root/cache"
printf 'vim.g.workspace_poc_test_config = true\n' > "$test_root/child-init.lua"
chmod 700 "$test_root/sockets"
git init -q -b main "$test_root/one space"
git -C "$test_root/one space" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m seed
git -C "$test_root/one space" worktree add -q -b feature-two "$test_root/two"
git init -q -b main "$test_root/other project"
git -C "$test_root/other project" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m seed
export XDG_CONFIG_HOME="$test_root/config"
export XDG_DATA_HOME="$test_root/data"
export XDG_STATE_HOME="$test_root/state"
export XDG_CACHE_HOME="$test_root/cache"
export NVIM_LOG_FILE="$test_root/nvim.log"
export NVIM_ROLE=parent
export NVIM_WORKSPACE_TMUX_SOCKET="$socket_name"
export NVIM_WORKSPACE_SOCKET_DIR="$test_root/sockets"
export NVIM_WORKSPACE_REGISTRY_DIR="$test_root/registry"
export NVIM_WORKSPACE_CHILD_INIT="$test_root/child-init.lua"
export WORKSPACE_POC_TEST_ROOT="$test_root"
export WORKSPACE_POC_TEST_SCRIPT="$config/scripts/workspace_agent.py"
export WORKSPACE_POC_TEST_CONFIG="$config"

WORKSPACE_POC_TEST_FILE="$repo_root/tests/ai_switch.lua" \
  nvim --headless --clean --cmd "set rtp^=$config" "+luafile $repo_root/tests/run_nvim.lua"
WORKSPACE_POC_TEST_FILE="$repo_root/tests/plugin_loader.lua" \
  nvim --headless --clean --cmd "set rtp^=$config" "+luafile $repo_root/tests/run_nvim.lua"

WORKSPACE_POC_TEST_FILE="$repo_root/tests/workspace_poc_rpc.lua" \
  nvim --headless --clean --cmd "set rtp^=$config" "+luafile $repo_root/tests/run_nvim.lua"

WORKSPACE_POC_TEST_FILE="$repo_root/tests/workspace_poc_registry.lua" \
  nvim --headless --clean --cmd "set rtp^=$config" "+luafile $repo_root/tests/run_nvim.lua"

WORKSPACE_POC_TEST_FILE="$repo_root/tests/workspace_poc_terminal_route.lua" \
  nvim --headless --clean --cmd "set rtp^=$config" "+luafile $repo_root/tests/run_nvim.lua"

WORKSPACE_POC_TEST_FILE="$repo_root/tests/workspace_poc_agent_view.lua" \
  nvim --headless --clean --cmd "set rtp^=$config" "+luafile $repo_root/tests/run_nvim.lua"

WORKSPACE_POC_TEST_FILE="$repo_root/tests/workspace_poc_git.lua" \
  nvim --headless --clean --cmd "set rtp^=$config" "+luafile $repo_root/tests/run_nvim.lua"

for stage in create reopen; do
  WORKSPACE_POC_TEST_STAGE="$stage" WORKSPACE_POC_TEST_FILE="$repo_root/tests/workspace_poc.lua" \
    nvim --headless --cmd "set rtp^=$config" \
    --cmd "lua package.preload.snacks = function() return dofile('$repo_root/tests/mock_snacks.lua') end" \
    -u "$config/init.lua" \
    "+luafile $repo_root/tests/run_nvim.lua"
done

workspace_count=$(tmux -L "$socket_name" list-sessions -F '#{session_name}' | rg '^ws-' | wc -l | tr -d ' ')
agent_count=$(tmux -L "$socket_name" list-sessions -F '#{session_name}' | rg '^wa-' | wc -l | tr -d ' ')
test "$workspace_count" -eq 5
test "$agent_count" -ge 2
printf 'five child and %s agent sessions survived both parent exits: ok\n' "$agent_count"

tmux -L "$socket_name" kill-server
mkdir -m 700 "$test_root/lifecycle-sockets"
export NVIM_WORKSPACE_TMUX_SOCKET="$lifecycle_socket_name"
export NVIM_WORKSPACE_SOCKET_DIR="$test_root/lifecycle-sockets"
WORKSPACE_POC_TEST_FILE="$repo_root/tests/workspace_poc_lifecycle.lua" \
  nvim --headless --cmd "set rtp^=$config" \
  --cmd "lua package.preload.snacks = function() return dofile('$repo_root/tests/mock_snacks.lua') end" \
  -u "$config/init.lua" \
  "+luafile $repo_root/tests/run_nvim.lua"

WORKSPACE_POC_TEST_FILE="$repo_root/tests/workspace_poc_git_workflow.lua" \
  nvim --headless --cmd "set rtp^=$config" \
  --cmd "lua package.preload.snacks = function() return dofile('$repo_root/tests/mock_snacks.lua') end" \
  -u "$config/init.lua" \
  "+luafile $repo_root/tests/run_nvim.lua"
