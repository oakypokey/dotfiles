local rpc = require('workspace_poc.rpc')
local root = vim.fn.tempname()
assert(vim.fn.mkdir(root, 'p') == 1)
local live = root .. '/live.sock'
local other = root .. '/other.sock'
local stale = root .. '/stale.sock'

local function wait_result(start)
  local result
  start(function(value) result = value end)
  assert(vim.wait(3000, function() return result ~= nil end, 10), 'RPC callback did not complete')
  return result
end

local child = vim.fn.jobstart({ vim.v.progpath, '--headless', '--clean', '--listen', live }, {
  detach = false,
  on_stderr = function() end,
})
assert(child > 0, 'could not start child Neovim')
assert(vim.wait(3000, function() return vim.uv.fs_stat(live) ~= nil end, 10), 'child socket did not appear')

local healthy = wait_result(function(callback) rpc.health(live, callback, { timeout = 1500 }) end)
assert(healthy.status == 'ok' and healthy.pid > 0, 'live child health query failed: ' .. vim.inspect(healthy))
local other_child = vim.fn.jobstart({ vim.v.progpath, '--headless', '--clean', '--listen', other })
assert(other_child > 0 and vim.wait(3000, function() return vim.uv.fs_stat(other) ~= nil end, 10),
  'second child socket did not appear')
local other_health = wait_result(function(callback) rpc.health(other, callback, { timeout = 1500 }) end)
assert(other_health.status == 'ok' and other_health.pid ~= healthy.pid, 'second child did not have distinct identity')
local mismatch = wait_result(function(callback)
  rpc.request(other, "luaeval(\"(function() vim.g.rpc_identity_operation = true; return true end)()\")", callback,
    { timeout = 1500, expected_pid = healthy.pid })
end)
assert(mismatch.status == 'identity_mismatch' and mismatch.expected_pid == healthy.pid and
  mismatch.actual_pid == other_health.pid, 'mismatched live server was not rejected: ' .. vim.inspect(mismatch))
local not_run = wait_result(function(callback)
  rpc.request(other, "exists('g:rpc_identity_operation')", callback)
end)
assert(not_run.status == 'ok' and not_run.value == '0', 'operation ran before identity validation')
local guarded = wait_result(function(callback)
  rpc.request(live, "luaeval(\"'guarded'\")", callback, { expected_pid = healthy.pid })
end)
assert(guarded.status == 'ok' and guarded.pid == healthy.pid and guarded.value == 'guarded',
  'matching PID identity guard failed')
local custom = wait_result(function(callback)
  rpc.request(live, "luaeval(" .. vim.inspect("'rpc-ready'") .. ')', callback)
end)
assert(custom.status == 'ok' and custom.value == 'rpc-ready', 'custom expression failed')

local absent = wait_result(function(callback) rpc.health(root .. '/missing.sock', callback) end)
assert(absent.status == 'unavailable', 'missing socket was not classified unavailable')

-- A filesystem entry that is not a listening Neovim socket must fail quickly.
local file = assert(io.open(stale, 'w'))
file:close()
local stale_result = wait_result(function(callback) rpc.health(stale, callback, { timeout = 1000 }) end)
assert(stale_result.status == 'unavailable', 'stale socket was not classified unavailable')

-- Recovery: once a server returns at the same path, subsequent requests work.
vim.fn.jobstop(child)
vim.fn.jobstop(other_child)
vim.wait(100)
vim.fn.delete(live)
child = vim.fn.jobstart({ vim.v.progpath, '--headless', '--clean', '--listen', live })
assert(child > 0 and vim.wait(3000, function() return vim.uv.fs_stat(live) ~= nil end, 10),
  'replacement child did not start')
local recovered = wait_result(function(callback) rpc.health(live, callback, { timeout = 1500 }) end)
assert(recovered.status == 'ok' and recovered.pid > 0 and recovered.pid ~= healthy.pid,
  'RPC did not recover against replacement child')

-- A connected server that cannot service a command is bounded by the timeout.
local hung = wait_result(function(callback)
  rpc.request(live, "luaeval(" .. vim.inspect("(function() vim.wait(1000); return 'late' end)()") .. ')',
    callback, { timeout = 50 })
end)
assert(hung.status == 'timeout', 'unresponsive child was not timed out: ' .. vim.inspect(hung))
local responsive_again = wait_result(function(callback) rpc.health(live, callback, { timeout = 2000 }) end)
assert(responsive_again.status == 'ok' and responsive_again.pid == recovered.pid,
  'child did not recover after a timed out request')

vim.fn.jobstop(child)
vim.fn.delete(root, 'rf')
print('workspace_poc rpc: ok')
