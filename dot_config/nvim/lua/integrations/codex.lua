-- Codex CLI in a Snacks terminal. Managed children also report lifecycle state
-- to their parent workspace through the same hook recorder as tmux agents.
local M = {}

local uv = vim.uv
local command
local options
local cwd

local source = debug.getinfo(1, 'S').source:sub(2)
local config_dir = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(source)))
local script = vim.fs.joinpath(config_dir, 'scripts', 'workspace_agent.py')

local function managed_child()
  if vim.env.NVIM_ROLE ~= 'child' then return nil end
  local path = uv.fs_realpath(vim.env.NVIM_WORKSPACE_PATH or cwd)
  if not path then return nil end
  local id = vim.fn.sha256(path):sub(1, 12)
  local directory = vim.env.NVIM_WORKSPACE_SOCKET_DIR or ('/tmp/nvim-workspaces-' .. uv.getuid())
  local socket = vim.fs.joinpath(directory, id .. '.sock')
  if vim.v.servername ~= socket then return nil end
  local tmux_socket = vim.env.NVIM_WORKSPACE_TMUX_SOCKET or 'nvim-workspaces-poc'
  return { id = id, directory = directory, path = path, socket = socket, tmux_socket = tmux_socket }
end

local function prepare()
  local executable = vim.fn.exepath('codex')
  assert(executable ~= '', 'Codex CLI is not installed')
  options = { cwd = cwd, win = { position = 'right', enter = true } }
  local child = managed_child()
  if not child then
    command = { executable }
    return
  end
  options.cwd = child.path
  local python = vim.fn.exepath('python3')
  assert(python ~= '' and uv.fs_stat(script), 'workspace agent recorder requires Python 3')
  local editor_mcp = {
    vim.v.progpath, '--clean', '-l', vim.fs.joinpath(config_dir, 'scripts/workspace-context-mcp.lua'),
    child.tmux_socket, child.path, child.socket,
  }
  require('workspace_poc.context').track()
  local agent_command = require('workspace_poc.agents.codex').command {
    python = python, script = script, editor_mcp = editor_mcp,
  }
  command = { python, script, 'run', '--' }
  vim.list_extend(command, agent_command)
  options.env = {
    NVIM_WORKSPACE_AGENT_STATE = vim.fs.joinpath(child.directory, 'agents', child.id .. '--codex.json'),
    NVIM_WORKSPACE_AGENT_RUN_ID = vim.fn.sha256(child.id .. tostring(uv.hrtime())):sub(1, 24),
    NVIM_WORKSPACE_AGENT_PROVIDER = 'codex',
    NVIM_WORKSPACE_AGENT_ORIGIN = 'child',
    NVIM_WORKSPACE_EDITOR_COMMAND = vim.json.encode(editor_mcp),
  }
end

local function current()
  if not command then return nil end
  return require('snacks.terminal').get(command, vim.tbl_extend('force', { create = false }, options))
end

local function attach_tmux_agent()
  local child = managed_child()
  if not child then return false end
  local target = 'ws-' .. child.id .. ':agent-codex'
  local check = vim.system({ 'tmux', '-L', child.tmux_socket, 'has-session', '-t', target }):wait(1000)
  if check.code ~= 0 then return false end
  local result = vim.system({ 'tmux', '-L', child.tmux_socket, 'select-window', '-t', target }, { text = true }):wait(1000)
  assert(result.code == 0, result.stderr)
  return true
end

function M.focus()
  if attach_tmux_agent() then return end
  local win = current()
  if win then return win:show():focus() end
  prepare()
  return require('snacks.terminal').open(command, options)
end

function M.toggle()
  if attach_tmux_agent() then return end
  local win = current()
  if win then return win:toggle() end
  return M.focus()
end

function M.stop()
  local win = current()
  if win then win:close() end
end

function M.setup()
  cwd = assert(uv.fs_realpath(vim.fn.getcwd()), 'working directory is unavailable')
  vim.keymap.set({ 'n', 't' }, '<C-.>', M.toggle, { desc = 'Toggle Codex' })
  vim.keymap.set('n', '<leader>ax', M.stop, { desc = 'Stop Codex' })
end

return M
