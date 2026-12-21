local manager = require('workspace_poc')
local uv = vim.uv
local root = assert(uv.fs_realpath(vim.env.WORKSPACE_POC_TEST_ROOT))
local first = root .. '/one space'
local id = vim.fn.sha256(first):sub(1, 12)
local socket = vim.env.NVIM_WORKSPACE_SOCKET_DIR .. '/' .. id .. '.sock'
local alternate = vim.env.NVIM_WORKSPACE_SOCKET_DIR .. '/alternate.sock'
local session = 'ws-' .. id
local sidebar = assert(vim.fn.bufnr('workspace-poc://sidebar'))

local function tmux(...)
  return vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET, ... }, { text = true }):wait(3000)
end

local function visible(text, project)
  local current_project
  for _, line in ipairs(vim.api.nvim_buf_get_lines(sidebar, 0, -1, false)) do
    current_project = line:match('^  ▾ (.+)$') or current_project
    if (not project or current_project == project) and line:find(text, 1, true) then return true end
  end
  return false
end

local function appears(text, project)
  return vim.wait(4000, function()
    return visible(text, project)
  end, 20)
end

local function child(code, address)
  address = address or socket
  local channel
  assert(vim.wait(4000, function()
    if not uv.fs_stat(address) then return false end
    local connected, value = pcall(vim.fn.sockconnect, 'pipe', address, { rpc = true })
    if not connected or value <= 0 then return false end
    channel = value
    return true
  end, 20), 'child socket did not accept a connection: ' .. address)
  local ok, value = pcall(vim.rpcrequest, channel, 'nvim_exec_lua', code, {})
  vim.fn.chanclose(channel)
  assert(ok, value)
  return value
end

local function open(wait_for_exit)
  if wait_for_exit then
    assert(vim.wait(4000, function()
      local opened, err = pcall(vim.cmd.WorkspacePocAdd, first)
      if not opened then
        assert(err:find('socket may still be active', 1, true), err)
      end
      return opened
    end, 100), 'old child kept listening after the tmux server exited')
  else
    vim.cmd.WorkspacePocAdd(first)
  end
  return child('return vim.fn.getpid()')
end

assert(appears('main [stopped]', 'one space'), 'registered workspace missing after tmux server exited')

local pid = open(true)
assert(not pcall(manager.unregister_workspace, first), 'unregister acted on a live editor')
assert(not pcall(manager.with_inactive_workspace, first, function() error('action ran while editor was live') end))
assert(child('return vim.fn.getpid()') == pid, 'unregister restarted the editor')

local confirmation, select = 1, vim.ui.select
vim.ui.select = function(choices, _, callback) callback(choices[confirmation], confirmation) end
local function stop()
  local result, reason
  manager.stop_workspace(first, function(stopped, err) result, reason = stopped, err end)
  assert(vim.wait(5000, function() return result ~= nil end, 20), 'stop did not complete')
  return result, reason
end
assert(stop() == false and child('return vim.fn.getpid()') == pid, 'cancelled stop exited the editor')
confirmation = 2

local buffer = child([[
  local buffer = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, { 'unsaved hidden buffer' })
  assert(vim.api.nvim_get_current_buf() ~= buffer and not vim.bo.modified)
  return buffer
]])
local stopped, reason = stop()
assert(not stopped and reason:find('modified child buffers', 1, true), 'stop missed a modified hidden buffer')
assert(child('return vim.api.nvim_buf_get_lines(' .. buffer .. ', 0, -1, false)[1]') == 'unsaved hidden buffer')
child('vim.api.nvim_buf_delete(' .. buffer .. ', { force = true })')

-- Add an agent after stop's preflight checks but before its child RPC request.
-- The second validation must catch the new window and leave the editor alive.
local rpc = require('workspace_poc.rpc')
local agents = require('workspace_poc.agents')
local eval_lua = rpc.eval_lua
local racing_agent = 'agent-race-test'
local injected = false
local start_blocked
agents.register('lifecycle-race-test', { command = function() return { 'sleep', '30' } end })
rpc.eval_lua = function(...)
  local started, start_error = pcall(agents.start, {
    id = id, path = first, name = session, socket = socket,
  }, 'lifecycle-race-test', 'blocked')
  start_blocked = not started and tostring(start_error):find('updating the workspace registry', 1, true) ~= nil
  local created = tmux('new-window', '-d', '-t', session, '-n', racing_agent, 'sleep 30')
  assert(created.code == 0, created.stderr)
  injected = true
  return eval_lua(...)
end
local race_stopped, race_reason = stop()
rpc.eval_lua = eval_lua
local race_agent_alive = tmux('list-windows', '-t', session, '-F', '#{window_name}')
local has_racing_agent = race_agent_alive.code == 0
  and race_agent_alive.stdout:find(racing_agent, 1, true) ~= nil
local race_pid = child('return vim.fn.getpid()')
if has_racing_agent then assert(tmux('kill-window', '-t', session .. ':' .. racing_agent).code == 0) end
assert(injected, 'stop did not reach the child RPC request')
assert(start_blocked, 'agent start was not blocked by the workspace registry reservation')
assert(not race_stopped and race_reason and (race_reason:find('agent', 1, true)
  or race_reason:find('topology', 1, true)),
  'stop did not reject an agent window created during confirmation')
assert(race_pid == pid, 'race-time agent window caused the editor to exit')
assert(has_racing_agent, 'race-time agent window was not alive when stop returned')

local agent = tmux('new-window', '-d', '-t', session, '-n', 'agent-test', 'sleep 30')
assert(agent.code == 0, agent.stderr)
local agent_ok, agent_error = pcall(manager.stop_workspace, first)
assert(not agent_ok and agent_error:find('Close agent windows', 1, true), 'stop accepted an active tmux agent')
assert(tmux('kill-window', '-t', session .. ':agent-test').code == 0)

local separate_agent = agents.start({ id = id, path = first, name = session, socket = socket },
  'lifecycle-race-test', 'separate')
local separate_session = 'wa-' .. id .. '-' .. separate_agent
assert(tmux('rename-window', '-t', separate_session .. ':', 'renamed-agent').code == 0)
agent_ok, agent_error = pcall(manager.stop_workspace, first)
assert(not agent_ok and agent_error:find('Stop active agents', 1, true),
  'stop accepted a live agent in its own tmux session after window rename')
assert(tmux('kill-session', '-t', separate_session).code == 0)

local terminal = child([[
  vim.cmd.enew()
  return vim.fn.jobstart({ 'sleep', '30' }, { term = true })
]])
stopped, reason = stop()
assert(not stopped and reason:find('active child terminals', 1, true), 'stop accepted an active child terminal')
child('vim.fn.jobstop(' .. terminal .. ')')
assert(vim.wait(2000, function() return child('return vim.fn.jobwait({' .. terminal .. '}, 0)[1]') ~= -1 end, 20))

child('vim.fn.serverstart(' .. vim.inspect(alternate) .. ')')
child('vim.fn.serverstop(' .. vim.inspect(socket) .. ')', alternate)
stopped, reason = stop()
assert(not stopped and reason:find('unavailable', 1, true), 'stop did not fail closed on missing RPC')
assert(child('return vim.fn.getpid()', alternate) == pid, 'missing RPC result caused exit')
child('vim.fn.serverstart(' .. vim.inspect(socket) .. ')', alternate)

assert(stop(), 'confirmed safe stop did not complete')
assert(appears('main [stopped]', 'one space'), 'stopped workspace disappeared')
local restarted = open()
assert(restarted ~= pid, 'opening a stopped workspace did not start a fresh editor')
child("vim.defer_fn(function() vim.cmd('qa') end, 100)")
assert(appears('main [stopped]', 'one space'), 'workspace disappeared after its only window closed')
assert(not uv.fs_lstat(socket), 'closed child left a live socket')
local next_pid = open()
assert(next_pid ~= restarted, 'reopen after external quit did not recover')
assert(stop(), 'could not stop recovered child')

vim.env.WORKSPACE_POC_PATH_NAME = 'one space'
local literal_env_path = root .. '/$WORKSPACE_POC_PATH_NAME'
assert(uv.fs_mkdir(literal_env_path, 448))
local literal_id = vim.fn.sha256(literal_env_path):sub(1, 12)
local registry = require('workspace_poc.registry').new(vim.env.NVIM_WORKSPACE_REGISTRY_DIR)
assert(registry.put({ id = literal_id, path = literal_env_path }))
assert(manager.with_inactive_workspace(literal_env_path, function(path, record)
  return path == literal_env_path and record.path == literal_env_path
end), 'literal environment path resolved to a different workspace')
assert(uv.fs_rmdir(literal_env_path))
manager.unregister_workspace(literal_env_path)
assert(manager.with_inactive_workspace(first, function(path, record)
  return path == first and record.path == first
end), 'unregistering the literal path removed the expanded workspace')

assert(manager.with_inactive_workspace(first, function(path) return path end) == first)
manager.unregister_workspace(first)
assert(vim.wait(3000, function()
  return not visible('main [stopped]', 'one space')
end, 25), 'unregistered main workspace remained visible')
assert(uv.fs_stat(first) and tmux('has-session', '-t', session).code ~= 0)
local git = vim.system({ 'git', '-C', first, 'show-ref', '--verify', 'refs/heads/main' }, { text = true }):wait()
assert(git.code == 0, 'unregister removed Git data')

local missing = root .. '/vanishing'
assert(uv.fs_mkdir(missing, 448))
vim.cmd.WorkspacePocAdd(missing)
local missing_socket = vim.env.NVIM_WORKSPACE_SOCKET_DIR .. '/' .. vim.fn.sha256(missing):sub(1, 12) .. '.sock'
assert(child('return vim.fn.getpid()', missing_socket) > 0)
local removed
manager.stop_workspace(missing, function(value, err) assert(value, err); removed = true end)
assert(vim.wait(5000, function() return removed end, 20))
assert(uv.fs_rmdir(missing))
assert(appears('vanishing [missing]'), 'workspace whose directory moved disappeared')
manager.unregister_workspace(vim.env.WORKSPACE_POC_TEST_ROOT .. '/vanishing')

local trailing_space = root .. '/trailing space '
assert(uv.fs_mkdir(trailing_space, 448))
vim.cmd.WorkspacePocAdd(trailing_space)
local trailing_socket = vim.env.NVIM_WORKSPACE_SOCKET_DIR .. '/'
  .. vim.fn.sha256(trailing_space):sub(1, 12) .. '.sock'
assert(vim.wait(3000, function() return uv.fs_stat(trailing_socket) ~= nil end, 20),
  'workspace with a trailing space did not start')
local trailing_done, trailing_error
manager.stop_workspace(trailing_space, function(value, err) trailing_done, trailing_error = value, err end)
assert(vim.wait(5000, function() return trailing_done ~= nil end, 20) and trailing_done, trailing_error)
manager.unregister_workspace(trailing_space)
assert(uv.fs_rmdir(trailing_space))

vim.ui.select = select
print('workspace registry recovery and safe lifecycle: ok')
