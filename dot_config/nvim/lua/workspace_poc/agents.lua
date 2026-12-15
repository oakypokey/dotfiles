-- Provider-neutral agent windows and durable lifecycle state.
local M = {}

local uv = vim.uv
local titles = require('workspace_poc.agent_titles')
local ancestry = require('workspace_poc.agent_ancestry')
local eval_child
local tmux_socket_name
local providers = {}
local tmux
local start_guard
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

local function missing_server(result)
  local message = result.stderr or ''
  return message:find('no server running', 1, true)
    or message:find('(No such file or directory)', 1, true)
end

local function windows(item)
  local result = tmux { 'list-windows', '-a', '-F',
    '#{session_name}\t#{window_name}\t#{@workspace_agent_id}\t#{@workspace_path}\t#{@workspace_id}' }
  local names = {}
  if result.code ~= 0 then
    if missing_server(result) then return names end
    error('Cannot verify agent windows: ' .. vim.trim(result.stderr or ''))
  end
  for line in result.stdout:gmatch('[^\n]+') do
    local session, name, id, path, workspace_id = line:match('^([^\t]+)\t([^\t]+)\t([^\t]*)\t([^\t]*)\t(.*)$')
    if name and (session == item.name or session:match('^wa%-') and workspace_id == item.id and id ~= '')
      and (path == item.path or uv.fs_realpath(path) == item.path) then
      names[name] = id ~= '' and id or true
    end
  end
  return names
end

local function agent_session_name(item, agent_id)
  return 'wa-' .. item.id .. '-' .. agent_id
end

local function active_agent_sessions(item)
  local result = tmux { 'list-sessions', '-F',
    '#{session_name}\t#{@workspace_id}\t#{@workspace_agent_owner}\t#{@workspace_path}' }
  local sessions = {}
  if result.code ~= 0 then
    if missing_server(result) then return sessions end
    error('Cannot verify agent sessions: ' .. vim.trim(result.stderr or ''))
  end
  for line in (result.stdout or ''):gmatch('[^\n]+') do
    local name, id, agent, path = line:match('^([^\t]+)\t([^\t]*)\t([^\t]*)\t(.*)$')
    if id == item.id and agent and agent:match('^[%w_-]+$')
      and name == agent_session_name(item, agent)
      and (path == item.path or uv.fs_realpath(path) == item.path) then
      sessions[agent] = name
    end
  end
  return sessions
end

local function owns_window(names, window, agent_id)
  return names[window] == agent_id or (window == 'agent-' .. agent_id and names[window] == true)
end

local function read_state(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok then return nil end
  local decoded, state = pcall(vim.json.decode, table.concat(lines, '\n'))
  return decoded and type(state) == 'table' and state or nil
end

local function reserved_windows(item)
  local names = windows(item)
  for agent_id in pairs(active_agent_sessions(item)) do
    local state = read_state(state_path(item, agent_id))
    if state and state.window then names[state.window] = agent_id end
  end
  return names
end

local function process_alive(state)
  return state.running and type(state.pid) == 'number' and uv.kill(state.pid, 0) == 0
end

function M.has_editor(item)
  return windows(item).editor ~= nil
end

function M.default_name(item, provider)
  local names = reserved_windows(item)
  local index = 1
  while names['agent-' .. provider .. '-' .. index] do index = index + 1 end
  return provider .. '-' .. index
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

function M.list(item, names)
  local sessions
  if names then
    sessions = item.agent_sessions or {}
  else
    names = windows(item)
    sessions = active_agent_sessions(item)
  end
  local known = {}
  local window_names = {}
  for window, agent_id in pairs(names) do
    if type(agent_id) == 'string' and agent_id:match('^[%w_-]+$') then
      known[agent_id] = true
      window_names[agent_id] = window
    end
  end
  for agent_id in pairs(sessions) do known[agent_id] = true end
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
    local window = window_names[agent_id] or state.window or 'agent-' .. agent_id
    local running = sessions[agent_id] ~= nil or owns_window(names, window, agent_id)
      or (state.origin == 'child' and names.editor and process_alive(state))
    if running then
      local status = state.status or 'starting'
      local children = {}
      for id, child in pairs(state.subagents or {}) do
        if provider ~= 'opencode' or ancestry.reaches_root(state, id) then
          children[#children + 1] = {
            id = id,
            label = child.type or 'subagent',
            status = status == 'disconnected' and child.status == 'working' and 'disconnected'
              or child.status or 'unknown',
            parent_id = child.parent_id,
            transcript_path = child.transcript_path,
          }
        end
      end
      table.sort(children, function(a, b) return a.id < b.id end)
      result[#result + 1] = {
        id = agent_id,
        name = titles.get(provider, state) or state.name,
        session_id = state.session_id,
        transcript_path = state.transcript_path,
        provider = provider,
        status = status,
        running = running,
        sequence = state.sequence,
        updated_at = state.updated_at,
        children = children,
      }
    end
  end
  table.sort(result, function(a, b)
    if a.provider == b.provider then
      local a_label = type(a.name) == 'string' and a.name:lower() or a.id
      local b_label = type(b.name) == 'string' and b.name:lower() or b.id
      return a_label == b_label and a.id < b.id or a_label < b_label
    end
    return a.provider < b.provider
  end)
  return result
end

function M.attach(item, agent_id)
  assert(agent_id:match('^[%w_-]+$'), 'invalid agent ID')
  local state = read_state(state_path(item, agent_id)) or {}
  local session = active_agent_sessions(item)[agent_id]
  if state.tmux_session and session ~= state.tmux_session then session = nil end
  if session then return session end
  local window = state.window or 'agent-' .. agent_id
  if owns_window(windows(item), window, agent_id) then
    local result = tmux { 'select-window', '-t', item.name .. ':' .. window }
    assert(result.code == 0, result.stderr)
    return item.name
  end
  assert(state.origin == 'child' and process_alive(state), 'agent is not running: ' .. agent_id)
  local provider = assert(state.provider, 'child agent provider is missing')
  M.editor(item)
  local socket = item.socket or vim.fs.joinpath(vim.fs.dirname(state_dir), item.id .. '.sock')
  eval_child(vim.tbl_extend('force', item, { socket = socket }), [[vim.schedule_wrap(function(provider)
    require("integrations." .. provider).focus()
  end)(_A) or 1]], provider, function(result)
    if result.status ~= 'ok' then
      vim.notify('Child agent RPC ' .. result.status .. ': ' .. agent_id, vim.log.levels.ERROR)
    end
  end)
  return item.name
end

function M.view(item, agent_id, child_id)
  assert(type(agent_id) == 'string' and agent_id:match('^[%w_-]+$'), 'invalid agent ID')
  local state = read_state(state_path(item, agent_id))
  if not state then return vim.notify('Agent metadata is no longer available', vim.log.levels.WARN) end
  return require('workspace_poc.agent_view').open(item, state, child_id)
end

function M.editor(item)
  local result = tmux { 'select-window', '-t', item.name .. ':editor' }
  assert(result.code == 0, result.stderr)
end

local function start(item, name, session_name)
  local provider = assert(providers[name], 'unknown agent provider: ' .. name)
  local label = session_name and vim.trim(session_name) or nil
  if label then
    assert(#label > 0 and #label <= 40 and label:match('^[%w][%w _%-]*$'),
      'agent name must be 1-40 letters, numbers, spaces, hyphens, or underscores')
  end
  local python = vim.fn.exepath('python3')
  assert(python ~= '' and uv.fs_stat(script), 'workspace agent event recorder requires Python 3')
  local run_id = vim.fn.sha256(item.id .. name .. tostring(uv.hrtime())):sub(1, 24)
  local agent_id = name .. '-' .. run_id:sub(1, 8)
  local window = label and ('agent-' .. label:lower():gsub('[ _]+', '-')) or ('agent-' .. agent_id)
  local agent_session = agent_session_name(item, agent_id)
  assert(not reserved_windows(item)[window], 'agent name is already in use: ' .. (label or agent_id))
  local path = state_path(item, agent_id)
  assert(not uv.fs_stat(path), 'agent ID collision: ' .. agent_id)
  local context = {
    workspace = item,
    python = python,
    script = script,
    editor_mcp = {
      vim.v.progpath, '--clean', '-l', vim.fs.joinpath(config_dir, 'scripts/workspace-context-mcp.lua'),
      tmux_socket_name, item.path, item.socket or vim.fs.joinpath(vim.fs.dirname(state_dir), item.id .. '.sock'),
    },
  }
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
    'NVIM_WORKSPACE_AGENT_WINDOW=' .. window,
    'NVIM_WORKSPACE_AGENT_TMUX_SESSION=' .. agent_session,
    'NVIM_WORKSPACE_TMUX_SOCKET=' .. tmux_socket_name,
    'NVIM_WORKSPACE_PATH=' .. item.path,
    'NVIM_WORKSPACE_ID=' .. item.id,
    'NVIM_WORKSPACE_EDITOR_COMMAND=' .. vim.json.encode(context.editor_mcp),
  }
  if label then command[#command + 1] = 'NVIM_WORKSPACE_AGENT_NAME=' .. label end
  for key, value in pairs(extra_env) do
    assert(type(key) == 'string' and key:match('^[A-Z][A-Z0-9_]*$') and type(value) == 'string',
      'invalid agent environment variable')
    command[#command + 1] = key .. '=' .. value
  end
  vim.list_extend(command, { python, script, 'run', '--' })
  vim.list_extend(command, agent_command)
  local quoted = {}
  for _, part in ipairs(command) do quoted[#quoted + 1] = vim.fn.shellescape(part) end
  local result = tmux { 'new-session', '-d', '-P', '-F', '#{session_id}', '-s', agent_session,
    '-n', window, '-c', item.path, 'sleep 3600' }
  assert(result.code == 0, result.stderr)
  local session_id = vim.trim(result.stdout or '')
  assert(session_id:match('^%$%d+$'), 'tmux did not report the agent session ID')
  local ok, err = pcall(function()
    for _, args in ipairs {
      { 'set-option', '-t', session_id, '@workspace_path', item.path },
      { 'set-option', '-t', session_id, '@workspace_id', item.id },
      { 'set-option', '-t', session_id, '@workspace_agent_owner', agent_id },
      { 'set-option', '-w', '-t', session_id .. ':' .. window, '@workspace_agent_id', agent_id },
    } do
      local tagged = tmux(args)
      assert(tagged.code == 0, tagged.stderr)
    end
    local root = tmux { 'display-message', '-p', '-t', session_id .. ':' .. window, '#{pane_id}' }
    assert(root.code == 0 and vim.trim(root.stdout or ''):match('^%%%d+$'), root.stderr)
    local pane = vim.trim(root.stdout)
    local tagged = tmux { 'set-option', '-p', '-t', pane, '@workspace_agent_root', '1' }
    assert(tagged.code == 0, tagged.stderr)
    local started = tmux { 'respawn-pane', '-k', '-c', item.path, '-t', pane, table.concat(quoted, ' ') }
    assert(started.code == 0, started.stderr)
  end)
  if not ok then
    tmux { 'kill-session', '-t', session_id }
    error(err)
  end
  return agent_id
end

function M.start(item, name, session_name)
  return start_guard(item, function() return start(item, name, session_name) end)
end

function M.setup(opts)
  tmux = assert(opts.tmux)
  tmux_socket_name = assert(opts.tmux_socket_name)
  eval_child = opts.eval_child
  start_guard = assert(opts.start_guard)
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
    if current ~= last_version or titles.changed() then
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
