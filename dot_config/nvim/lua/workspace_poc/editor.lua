-- Identify the editor pane before addressing its RPC socket.
local M = {}
local probe = require('workspace_poc.probe')
local rpc = require('workspace_poc.rpc')

local function lookup(socket_name, item, callback, timeout)
  local fields = '#{session_name}\t#{==:#{window_name},editor}\t#{pane_pid}\t#{pane_dead}\t#{window_linked}\t#{@workspace_path}'
  probe.run({ 'tmux', '-L', socket_name, 'list-panes', '-s', '-t', '=' .. item.name, '-F', fields }, timeout or 1000,
    function(result)
      if result.timed_out then return callback(nil, { status = 'timeout' }) end
      if result.code ~= 0 then return callback(nil, { status = 'unavailable' }) end
      local pid
      for line in (result.stdout or ''):gmatch('[^\n]+') do
        local name, editor, pane_pid, dead, linked, path = line:match('^([^\t]+)\t([01])\t(%d+)\t([01])\t([01])\t(.+)$')
        if not name or name ~= item.name or (path ~= item.path and vim.uv.fs_realpath(path) ~= item.path) then
          return callback(nil, { status = 'identity_mismatch' })
        end
        if editor == '1' and dead == '0' then
          if pid or linked == '1' then return callback(nil, { status = 'identity_mismatch' }) end
          pid = tonumber(pane_pid)
        end
      end
      if not pid then return callback(nil, { status = 'unavailable' }) end
      callback(pid)
    end)
end

function M.eval(socket_name, item, expression, arg, callback, opts)
  local timeout = opts and opts.timeout
  lookup(socket_name, item, function(pid, failure)
    if not pid then return callback(failure) end
    rpc.eval_lua(item.socket, expression, arg, callback, { expected_pid = pid, timeout = timeout })
  end, timeout)
end

function M.health(socket_name, item, callback)
  lookup(socket_name, item, function(pid)
    if not pid then return callback(false) end
    rpc.health(item.socket, function(result) callback(result.status == 'ok') end, { expected_pid = pid })
  end)
end

return M
