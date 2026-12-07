local M = {}

local shared_keys = {
  { mode = 'n', lhs = '<leader>aa' },
  { mode = 'x', lhs = '<leader>aa' },
  { mode = 'n', lhs = '<leader>as' },
  { mode = 'x', lhs = '<leader>as' },
  { mode = 'n', lhs = '<leader>ao' },
  { mode = 'x', lhs = '<leader>ao' },
  { mode = 'n', lhs = '<leader>aO' },
  { mode = 'n', lhs = '<leader>ab' },
  { mode = 'n', lhs = '<leader>am' },
  { mode = 'n', lhs = '<leader>ar' },
  { mode = 'n', lhs = '<leader>aC' },
  { mode = 'n', lhs = '<leader>ax' },
  { mode = 'n', lhs = '<leader>aA' },
  { mode = 'n', lhs = '<leader>ad' },
  { mode = 'n', lhs = '<C-.>' },
  { mode = 't', lhs = '<C-.>' },
}

local function clear_ai_keys()
  for _, key in ipairs(shared_keys) do
    pcall(vim.keymap.del, key.mode, key.lhs)
  end
end

local function load_plugin(name)
  local plugin = require('zpack').get_plugin(name)
  if not plugin then return end
  if plugin.status ~= 'loaded' then vim.cmd.packadd(name) end
end

local setup = {
  ['claudecode.nvim'] = function() require('integrations.claudecode').setup(nil, require('integrations.claudecode').opts) end,
  ['opencode.nvim'] = function() require('integrations.opencode').setup() end,
  codex = function() require('integrations.codex').setup() end,
}

function M.switch(name)
  assert(setup[name], 'unknown AI integration: ' .. tostring(name))
  -- Switching keymaps must not terminate another provider's active session.
  clear_ai_keys()
  vim.g.ai_integration = name:gsub('%.nvim$', '')
  if name ~= 'codex' then load_plugin(name) end
  setup[name]()

  local label = ({ ['claudecode.nvim'] = 'Claude Code', ['opencode.nvim'] = 'OpenCode', codex = 'Codex' })[name]
  vim.notify('Using ' .. label, vim.log.levels.INFO)
end

function M.setup()
  vim.keymap.set('n', '<leader>tad', function() M.switch 'claudecode.nvim' end, { desc = 'Use Clau[d]e integration' })
  vim.keymap.set('n', '<leader>tao', function() M.switch 'opencode.nvim' end, { desc = 'Use [O]penCode integration' })
  vim.keymap.set('n', '<leader>tac', function() M.switch 'codex' end, { desc = 'Use [C]odex integration' })
end

return M
