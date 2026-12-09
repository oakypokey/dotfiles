-- Bounded, asynchronous requests to a child Neovim server.
local M = {}

local probe = require('workspace_poc.probe')

local function with_identity_guard(expression, expected_pid)
  -- Interactive Neovim may put the RPC server in a direct embedded child of the TUI.
  local source = ([[(function()
    local pid = vim.fn.getpid()
    local pane_pid = %d
    local embedded = vim.env.NVIM_ROLE == "child"
      and vim.v.argv[2] == "--embed" and vim.uv.os_getppid() == pane_pid
    if pid ~= pane_pid and not embedded then
      return vim.json.encode({ identity_mismatch = true, pid = pid })
    end
    local value = vim.api.nvim_eval(_A)
    return vim.json.encode({ pid = pid, pane_pid = pane_pid, value = value })
  end)()]]):format(expected_pid)
  -- The target expression is passed as luaeval's data argument, not code
  -- concatenated into the Lua wrapper. Identity check and operation are one
  -- evaluation on the child.
  return 'luaeval(' .. vim.fn.string(source) .. ', ' .. vim.fn.string(expression) .. ')'
end

--- Evaluate an expression in a child Neovim, without blocking the event loop.
--- Callback receives { status = 'ok'|'unavailable'|'timeout'|'error', value?, error? }.
function M.request(socket, expression, callback, opts)
  opts = opts or {}
  assert(type(socket) == 'string' and socket ~= '', 'socket path is required')
  assert(type(expression) == 'string' and expression ~= '', 'expression is required')
  assert(type(callback) == 'function', 'callback is required')
  local expected_pid = opts.expected_pid and assert(tonumber(opts.expected_pid), 'expected_pid must be numeric')
  if expected_pid then
    assert(expected_pid > 0, 'expected_pid must be positive')
    expression = with_identity_guard(expression, expected_pid)
  end
  if not vim.uv.fs_stat(socket) then
    vim.schedule(function() callback({ status = 'unavailable', error = 'socket does not exist' }) end)
    return
  end

  probe.run({ vim.v.progpath, '--server', socket, '--remote-expr', expression }, opts.timeout or 1000,
    function(result)
      if result.timed_out then
        return callback({ status = 'timeout', error = 'child RPC timed out' })
      end
      if result.code == 0 then
        local value = vim.trim(result.stdout or '')
        if expected_pid then
          local decoded_ok, envelope = pcall(vim.json.decode, value)
          if not decoded_ok or type(envelope) ~= 'table' then
            return callback({ status = 'error', error = 'invalid identity-guard response' })
          end
          if envelope.identity_mismatch then
            return callback({ status = 'identity_mismatch', expected_pid = expected_pid,
              actual_pid = tonumber(envelope.pid), error = 'child process identity changed' })
          end
          if envelope.pane_pid ~= expected_pid then
            return callback({ status = 'error', error = 'invalid identity-guard response' })
          end
          return callback({ status = 'ok', value = envelope.value, pid = envelope.pid })
        end
        return callback({ status = 'ok', value = value })
      end
      local stderr = vim.trim(result.stderr or '')
      local status = stderr:find('E247:', 1, true) and 'unavailable' or 'error'
      callback({ status = status, error = stderr })
    end)
end

function M.eval_lua(socket, expression, arg, callback, opts)
  local lua = vim.fn.string((expression:gsub('\n', ' ')))
  local data = vim.fn.string(vim.json.encode(arg))
  M.request(socket, 'luaeval(' .. lua .. ', json_decode(' .. data .. '))', callback, opts)
end

--- Query a small, stable health value from a live child.
function M.health(socket, callback, opts)
  M.request(socket, "luaeval('vim.fn.getpid()')", function(result)
    if result.status == 'ok' then
      local pid = tonumber(result.value)
      if not pid or pid <= 0 then
        callback({ status = 'error', error = 'invalid health response' })
        return
      end
      result.pid = pid
    end
    callback(result)
  end, opts)
end

return M
