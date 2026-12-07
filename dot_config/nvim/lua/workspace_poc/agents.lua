-- Provider-neutral agent windows and durable lifecycle state.
local M = {}

local uv = vim.uv
local providers = {}
local tmux
local state_dir
local watcher
local poller
local on_change
local pending = false

local source_file = debug.getinfo(1, 'S').source:sub(2)
local config_dir = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(source_file)))
local script = vim.fs.joinpath(config_dir, 'scripts', 'workspace_agent.py')

local function notify_change()
  if pending or not on_change then return end
  pending = true
  vim.schedule(function()
    pending = false
    if on_change then on_change() end
  end)
end

local function state_path(item, provider)
  return vim.fs.joinpath(state_dir, item.id .. '--' .. provider .. '.json')
end

local function windows(item)
  local result = tmux { 'list-windows', '-t', item.name, '-F', '#{window_name}' }
  local names = {}
  if result.code == 0 then
    for name in result.stdout:gmatch('[^\n]+') do names[name] = true end
  end
  return names
end

local function read_state(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok then return nil end
  local decoded, state = pcall(vim.json.decode, table.concat(lines, '\n'))
  return decoded and type(state) == 'table' and state or nil
end

local function process_alive(state)
  return state.running and type(state.pid) == 'number' and uv.kill(state.pid, 0) == 0
end

function M.register(name, provider)
  assert(name:match('^[%w_-]+$'), 'invalid agent provider name')
  assert(type(provider) == 'table' and type(provider.command) == 'function', 'provider needs command(context)')
  providers[name] = provider
end

function M.available()
  local names = {}
  for name in pairs(providers) do names[#names + 1] = name end
  table.sort(names)
  return names
end

function M.list(item)
  local names = windows(item)
  local known = {}
  for window in pairs(names) do
    local provider = window:match('^agent%-([%w_-]+)$')
    if provider then known[provider] = true end
  end
  local scan = uv.fs_scandir(state_dir)
  if scan then
    while true do
      local file = uv.fs_scandir_next(scan)
      if not file then break end
      local provider = file:match('^' .. item.id .. '%-%-([%w_-]+)%.json$')
      if provider then known[provider] = true end
    end
  end
  local result = {}
  for provider in pairs(known) do
    local state = read_state(state_path(item, provider)) or {}
    local running = names['agent-' .. provider] == true or process_alive(state)
    local status = state.status or (running and 'starting' or 'unknown')
    if not running and state.running then status = 'disconnected' end
    result[#result + 1] = {
      provider = provider,
      status = status,
      running = running,
      sequence = state.sequence,
      updated_at = state.updated_at,
    }
  end
  table.sort(result, function(a, b) return a.provider < b.provider end)
  return result
end

function M.attach(item, name)
  if windows(item)['agent-' .. name] then
    local result = tmux { 'select-window', '-t', item.name .. ':agent-' .. name }
    assert(result.code == 0, result.stderr)
    return
  end
  local state = read_state(state_path(item, name)) or {}
  assert(state.origin == 'child' and process_alive(state), 'agent is not running: ' .. name)
  M.editor(item)
  local socket = item.socket or vim.fs.joinpath(vim.fs.dirname(state_dir), item.id .. '.sock')
  local channel = assert(vim.fn.sockconnect('pipe', socket, { rpc = true }), 'child RPC unavailable')
  assert(channel > 0, 'child RPC unavailable')
  local ok, err = pcall(vim.rpcrequest, channel, 'nvim_exec_lua',
    'vim.schedule(function() require("integrations.' .. name .. '").focus() end)', {})
  vim.fn.chanclose(channel)
  assert(ok, err)
end

function M.editor(item)
  local result = tmux { 'select-window', '-t', item.name .. ':editor' }
  assert(result.code == 0, result.stderr)
end

function M.start(item, name)
  local provider = assert(providers[name], 'unknown agent provider: ' .. name)
  if windows(item)['agent-' .. name] then M.attach(item, name); return end
  local state = read_state(state_path(item, name)) or {}
  if state.origin == 'child' and process_alive(state) then M.attach(item, name); return end
  local python = vim.fn.exepath('python3')
  assert(python ~= '' and uv.fs_stat(script), 'workspace agent event recorder requires Python 3')
  local path = state_path(item, name)
  local run_id = vim.fn.sha256(item.id .. name .. tostring(uv.hrtime())):sub(1, 24)
  local context = { workspace = item, python = python, script = script }
  local agent_command = provider.command(context)
  assert(type(agent_command) == 'table' and #agent_command > 0, 'provider returned no command')
  local command = {
    'env', '-u', 'NVIM', '-u', 'NVIM_ROLE',
    'NVIM_WORKSPACE_AGENT_STATE=' .. path,
    'NVIM_WORKSPACE_AGENT_RUN_ID=' .. run_id,
    'NVIM_WORKSPACE_AGENT_PROVIDER=' .. name,
    python, script, 'run', '--',
  }
  vim.list_extend(command, agent_command)
  local quoted = {}
  for _, part in ipairs(command) do quoted[#quoted + 1] = vim.fn.shellescape(part) end
  local result = tmux { 'new-window', '-d', '-t', item.name, '-n', 'agent-' .. name, '-c', item.path,
    table.concat(quoted, ' ') }
  assert(result.code == 0, result.stderr)
  M.attach(item, name)
end

function M.setup(opts)
  tmux = assert(opts.tmux)
  state_dir = vim.fs.joinpath(assert(opts.socket_dir), 'agents')
  if not uv.fs_stat(state_dir) then assert(uv.fs_mkdir(state_dir, 448), 'cannot create agent state directory') end
  local stat = assert(uv.fs_stat(state_dir))
  assert(stat.uid == uv.getuid() and stat.type == 'directory' and bit.band(stat.mode, 63) == 0,
    'agent state directory must be private')
  M.register('codex', require('workspace_poc.agents.codex'))
  on_change = opts.on_change
  watcher = uv.new_fs_event()
  if watcher then
    local ok = watcher:start(state_dir, {}, notify_change)
    if not ok then watcher:close(); watcher = nil end
  end
  local function version()
    local current = uv.fs_stat(state_dir)
    if not current then return '' end
    return current.mtime.sec .. ':' .. current.mtime.nsec
  end
  local last_version = version()
  poller = uv.new_timer()
  poller:start(2000, 2000, function()
    local current = version()
    if current ~= last_version then
      last_version = current
      notify_change()
    end
  end)
end

function M.close()
  on_change = nil
  if watcher then watcher:stop(); watcher:close(); watcher = nil end
  if poller then poller:stop(); poller:close(); poller = nil end
end

return M
