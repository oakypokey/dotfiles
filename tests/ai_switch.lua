vim.g.mapleader = ' '
local called = {}
local stopped = false
package.loaded.zpack = { get_plugin = function() return { status = 'loaded' } end }
package.loaded['integrations.claudecode'] = {
  opts = {},
  setup = function() called.claudecode = true end,
  stop = function() stopped = true end,
}
package.loaded['integrations.opencode'] = { setup = function() called.opencode = true end }
package.loaded['integrations.codex'] = { setup = function() called.codex = true end }

local switch = require('plugins.integrations.ai_switch')
switch.setup()
for _, pair in ipairs { { 'tad', 'claudecode' }, { 'tao', 'opencode' }, { 'tac', 'codex' } } do
  assert(vim.fn.maparg(' ' .. pair[1], 'n') ~= '', 'missing agent selector: ' .. pair[1])
  local name = pair[2] == 'codex' and 'codex' or pair[2] .. '.nvim'
  switch.switch(name)
  assert(vim.g.ai_integration == pair[2] and called[pair[2]], 'wrong integration selected: ' .. pair[2])
end
assert(not stopped, 'switching integrations stopped a running agent')
assert(vim.fn.maparg(' to', 'n') == '', 'agent selector still shadows Neotest output')
print('three agent selectors: ok')
