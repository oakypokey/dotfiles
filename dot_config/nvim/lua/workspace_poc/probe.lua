-- Bound external health and RPC helpers even if they ignore SIGTERM.
local M = {}
local pending = {}

function M.run(command, timeout, callback, opts)
  local process, timer
  local done = false
  local function finish(result)
    if done then return end
    done = true
    if timer then
      pending[timer] = nil
      timer:stop()
      timer:close()
    end
    if result then vim.schedule(function() callback(result) end) end
  end
  local function stop(result)
    pcall(process.kill, process, 9)
    finish(result)
  end
  local ok, result = pcall(vim.system, command, opts or { text = true }, finish)
  if not ok then
    finish({ code = -1, stderr = tostring(result) })
    return
  end
  process = result
  timer = vim.uv.new_timer()
  pending[timer] = stop
  timer:start(timeout, 0, function()
    stop({ code = 124, timed_out = true, stderr = 'probe timed out' })
  end)
end

function M.close()
  for _, stop in pairs(pending) do stop() end
end

return M
