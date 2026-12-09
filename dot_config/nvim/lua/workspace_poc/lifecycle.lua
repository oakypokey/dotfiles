local M = {}

local rpc = require('workspace_poc.rpc')
local agents = require('workspace_poc.agents')
local uv = vim.uv
local ffi = require('ffi')
ffi.cdef('int flock(int fd, int operation);')

-- Serialize registration, startup, and unregister across parent processes.
-- The OS releases the lock if a parent dies.
local function lock_registry(store)
  assert(store.read())
  local fd = assert(uv.fs_open(store.path, 'r', 0))
  if ffi.C.flock(fd, 6) ~= 0 then -- LOCK_EX | LOCK_NB
    uv.fs_close(fd)
    error('Another parent is updating the workspace registry. Try again')
  end
  return function()
    if fd then uv.fs_close(fd); fd = nil end
  end
end

function M.with_registry(store, action)
  local unlock = lock_registry(store)
  local ok, result = pcall(function() return action(assert(store.read())) end)
  unlock()
  if not ok then error(result, 0) end
  return result
end

-- Return the exact session ID. A failed query is different from a missing session.
function M.session(tmux, item)
  local result = tmux { 'list-sessions', '-F', '#{session_name}\t#{session_id}\t#{@workspace_path}' }
  if result.code ~= 0 then
    local error_text = result.stderr or ''
    if error_text:find('no server running', 1, true)
      or error_text:find('(No such file or directory)', 1, true) then return end
    error('Cannot verify tmux sessions: ' .. vim.trim(error_text))
  end
  for line in (result.stdout or ''):gmatch('[^\n]+') do
    local name, id, path = line:match('^([^\t]+)\t(%$%d+)\t(.*)$')
    if name == item.name then
      assert(path == item.path or uv.fs_realpath(path) == item.path,
        'Tmux session has different workspace metadata: ' .. item.name)
      return id
    end
  end
end

function M.assert_inactive(tmux, item)
  assert(not M.session(tmux, item), 'Stop the workspace first')
  assert(#agents.list(item, { editor = true }) == 0, 'Stop active child agents first')
  local socket = uv.fs_lstat(item.socket)
  if not socket then return end
  assert(socket.type == 'socket', 'Child RPC path is not a socket: ' .. item.socket)
  local connected
  local pipe = uv.new_pipe(false)
  pipe:connect(item.socket, function(err) connected = err or true end)
  vim.wait(1000, function() return connected ~= nil end, 20)
  pipe:close()
  assert(type(connected) == 'string' and (connected:match('^ECONNREFUSED') or connected:match('^ENOENT')),
    'Child RPC socket may still be active: ' .. item.socket)
  assert(not M.session(tmux, item), 'Workspace restarted. Stop it first')
end

local pane_format = table.concat({
  '#{==:#{window_name},editor}', '#{window_linked}', '#{pane_dead}', '#{pane_pid}',
  '#{session_id}', '#{session_name}', '#{window_id}', '#{pane_id}', '#{@workspace_agent_id}', '#{@workspace_path}',
}, '\t')

local function strip_line_ending(value)
  return (value or ''):gsub('\r?\n$', '')
end

local function single_editor(tmux, session, item)
  local result = tmux { 'list-panes', '-s', '-t', session, '-F', pane_format }
  assert(result.code == 0, 'Cannot inspect workspace panes: ' .. vim.trim(result.stderr or ''))
  local panes = strip_line_ending(result.stdout)
  local pid, session_id, name, path = panes:match('^1\t0\t0\t(%d+)\t(%$%d+)\t([^\t]+)\t@%d+\t%%%d+\t\t([^\n]+)$')
  assert(pid, 'Close agent windows and any extra or linked workspace panes before stopping the workspace')
  assert(session_id == session and name == item.name and (path == item.path or uv.fs_realpath(path) == item.path),
    'Workspace topology changed. Try again')
  return tonumber(pid), panes
end

local function assert_no_agents(item)
  assert(#agents.list(item, { editor = true }) == 0, 'Stop active child agents before stopping the workspace')
end

function M.stop(tmux, socket_name, store, item, callback)
  local session = M.session(tmux, item)
  if not session then
    M.assert_inactive(tmux, item)
    return callback(true)
  end
  local pid, panes = single_editor(tmux, session, item)
  assert_no_agents(item)
  vim.ui.select({ 'Keep workspace running', 'Stop workspace' }, {
    prompt = 'Quit the child editor for ' .. item.path .. '?',
  }, function(_, choice)
    if choice ~= 2 then return callback(false) end
    local unlock
    local function finish(stopped, err)
      if unlock then unlock() end
      callback(stopped, err)
    end
    local ok, err = pcall(function()
      unlock = lock_registry(store)
      local current_pid, current_panes = single_editor(tmux, session, item)
      assert(current_pid == pid and current_panes == panes, 'Workspace changed during confirmation. Try again')
      assert_no_agents(item)
    end)
    if not ok then return finish(false, err) end
    local data = {
      command = { 'tmux', '-L', socket_name, 'list-panes', '-s', '-t', session, '-F', pane_format },
      panes = panes,
      deadline = math.floor(vim.uv.hrtime() / 1e6) + 1250,
    }
    local started, rpc_err = pcall(rpc.eval_lua, item.socket, [[(function()
      local function valid_topology()
        if vim.uv.hrtime() / 1e6 >= _A.deadline then return false end
        local ok, process = pcall(vim.system, _A.command, { text = true })
        if not ok then return false end
        local result = process:wait(250)
        return result.code == 0 and (result.stdout or ''):gsub('\r?\n$', '') == _A.panes
          and vim.uv.hrtime() / 1e6 < _A.deadline
      end
      local function unsafe()
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
          if vim.bo[buf].modified then return 'modified' end
          local job = vim.b[buf].terminal_job_id
          if job and vim.fn.jobwait({job}, 0)[1] == -1 then return 'terminal' end
        end
      end
      local reason = unsafe()
      if reason then return reason end
      if not valid_topology() then return 'topology' end
      vim.defer_fn(function()
        if valid_topology() and not unsafe() then pcall(vim.cmd, 'qa') end
      end, 50)
      return 'exiting'
    end)()]], data, function(result)
      if result.status ~= 'ok' then
        return finish(false, 'Cannot verify child editor buffers: ' .. result.status)
      end
      if result.value == 'modified' then
        return finish(false, 'Save or discard modified child buffers before stopping the workspace')
      end
      if result.value == 'terminal' then
        return finish(false, 'Close active child terminals before stopping the workspace')
      end
      if result.value == 'topology' then
        return finish(false, 'Workspace topology changed. Try again')
      end
      if result.value ~= 'exiting' then
        return finish(false, 'Child RPC socket belongs to a different editor')
      end
      local deadline = uv.now() + 2500
      local function verify_exit()
        local checked, current = pcall(M.session, tmux, item)
        if checked and not current then return finish(true) end
        if not checked then
          if uv.now() >= deadline then return finish(false, current) end
          return vim.defer_fn(verify_exit, 100)
        end
        if current ~= session or uv.now() >= deadline then
          return finish(false, 'Workspace remains active. Check the child editor and panes')
        end
        vim.defer_fn(verify_exit, 100)
      end
      verify_exit()
    end, { expected_pid = pid, timeout = 1500 })
    if not started then finish(false, rpc_err) end
  end)
end

return M
