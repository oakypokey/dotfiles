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

local function state_path(item, agent_id)
  return vim.fs.joinpath(state_dir, item.id .. '--' .. agent_id .. '.json')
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
  local preferred = { claude = 1, opencode = 2, codex = 3 }
  table.sort(names, function(a, b)
    if preferred[a] and preferred[b] then return preferred[a] < preferred[b] end
    if preferred[a] then return true end
    if preferred[b] then return false end
    return a < b
  end)
  return names
end

function M.list(item)
  local names = windows(item)
  local known = {}
  for window in pairs(names) do
    local agent_id = window:match('^agent%-([%w_-]+)$')
    if agent_id then known[agent_id] = true end
  end
  local scan = uv.fs_scandir(state_dir)
  if scan then
    while true do
      local file = uv.fs_scandir_next(scan)
      if not file then break end
      local agent_id = file:match('^' .. item.id .. '%-%-([%w_-]+)%.json$')
      if agent_id then known[agent_id] = true end
    end
  end
  local result = {}
  for agent_id in pairs(known) do
    local state = read_state(state_path(item, agent_id)) or {}
    local provider = state.provider or agent_id:match('^(.-)%-%x%x%x%x%x%x%x%x$') or agent_id
    local running = names['agent-' .. agent_id] == true or process_alive(state)
    local status = state.status or (running and 'starting' or 'unknown')
    if not running and state.running then status = 'disconnected' end
    local children = {}
    for id, child in pairs(state.subagents or {}) do
      children[#children + 1] = {
        id = id,
        label = child.type or 'subagent',
        status = status == 'disconnected' and child.status == 'working' and 'disconnected'
          or child.status or 'unknown',
        parent_id = child.parent_id,
      }
    end
    table.sort(children, function(a, b) return a.id < b.id end)
    result[#result + 1] = {
      id = agent_id,
      provider = provider,
      status = status,
      running = running,
      sequence = state.sequence,
      updated_at = state.updated_at,
      children = children,
    }
  end
  table.sort(result, function(a, b)
    if a.provider == b.provider then return a.id < b.id end
    return a.provider < b.provider
  end)
  return result
end

function M.attach(item, agent_id)
  assert(agent_id:match('^[%w_-]+$'), 'invalid agent ID')
  if windows(item)['agent-' .. agent_id] then
    local result = tmux { 'select-window', '-t', item.name .. ':agent-' .. agent_id }
    assert(result.code == 0, result.stderr)
    return
  end
  local state = read_state(state_path(item, agent_id)) or {}
  assert(state.origin == 'child' and process_alive(state), 'agent is not running: ' .. agent_id)
  local provider = assert(state.provider, 'child agent provider is missing')
  M.editor(item)
  local socket = item.socket or vim.fs.joinpath(vim.fs.dirname(state_dir), item.id .. '.sock')
  local channel = assert(vim.fn.sockconnect('pipe', socket, { rpc = true }), 'child RPC unavailable')
  assert(channel > 0, 'child RPC unavailable')
  local ok, err = pcall(vim.rpcrequest, channel, 'nvim_exec_lua',
    'vim.schedule(function() require("integrations.' .. provider .. '").focus() end)', {})
  vim.fn.chanclose(channel)
  assert(ok, err)
end

function M.editor(item)
  local result = tmux { 'select-window', '-t', item.name .. ':editor' }
  assert(result.code == 0, result.stderr)
end

function M.start(item, name)
  local provider = assert(providers[name], 'unknown agent provider: ' .. name)
  local python = vim.fn.exepath('python3')
  assert(python ~= '' and uv.fs_stat(script), 'workspace agent event recorder requires Python 3')
  local run_id = vim.fn.sha256(item.id .. name .. tostring(uv.hrtime())):sub(1, 24)
  local agent_id = name .. '-' .. run_id:sub(1, 8)
  local path = state_path(item, agent_id)
  assert(not uv.fs_stat(path), 'agent ID collision: ' .. agent_id)
  local context = { workspace = item, python = python, script = script }
  local agent_command = provider.command(context)
  assert(type(agent_command) == 'table' and #agent_command > 0, 'provider returned no command')
  local extra_env = provider.env and provider.env(context) or {}
  assert(type(extra_env) == 'table', 'provider env(context) must return a table')
  local command = {
    'env', '-u', 'NVIM', '-u', 'NVIM_ROLE',
    'NVIM_WORKSPACE_AGENT_STATE=' .. path,
    'NVIM_WORKSPACE_AGENT_RUN_ID=' .. run_id,
    'NVIM_WORKSPACE_AGENT_PROVIDER=' .. name,
    'NVIM_WORKSPACE_AGENT_ID=' .. agent_id,
  }
  for key, value in pairs(extra_env) do
    assert(type(key) == 'string' and key:match('^[A-Z][A-Z0-9_]*$') and type(value) == 'string',
      'invalid agent environment variable')
    command[#command + 1] = key .. '=' .. value
  end
  vim.list_extend(command, { python, script, 'run', '--' })
  vim.list_extend(command, agent_command)
  local quoted = {}
  for _, part in ipairs(command) do quoted[#quoted + 1] = vim.fn.shellescape(part) end
  local result = tmux { 'new-window', '-d', '-t', item.name, '-n', 'agent-' .. agent_id, '-c', item.path,
    table.concat(quoted, ' ') }
  assert(result.code == 0, result.stderr)
  M.attach(item, agent_id)
  return agent_id
end

function M.setup(opts)
  tmux = assert(opts.tmux)
  state_dir = vim.fs.joinpath(assert(opts.socket_dir), 'agents')
  if not uv.fs_stat(state_dir) then assert(uv.fs_mkdir(state_dir, 448), 'cannot create agent state directory') end
  local stat = assert(uv.fs_stat(state_dir))
  assert(stat.uid == uv.getuid() and stat.type == 'directory' and bit.band(stat.mode, 63) == 0,
    'agent state directory must be private')
  M.register('codex', require('workspace_poc.agents.codex'))
  M.register('claude', require('workspace_poc.agents.claude'))
  M.register('opencode', require('workspace_poc.agents.opencode'))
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
