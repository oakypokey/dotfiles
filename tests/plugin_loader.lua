vim.g.mapleader = ' '
package.loaded.lang = {}
local spec_count
package.loaded.zpack = {
  setup = function(opts) spec_count = #opts.spec end,
  get_plugin = function() return { status = 'loaded' } end,
}
require('plugins')
assert(spec_count and spec_count > 0, 'plugin specs were not read from the branch config')
assert(vim.fn.maparg(' tac', 'n') ~= '', 'branch Codex mapping is missing')
vim.env.OPENCODE_CONFIG_CONTENT = nil
local script = vim.fs.joinpath(vim.fn.getcwd(), 'dot_config', 'nvim', 'scripts', 'workspace_agent.py')
local env = require('workspace_poc.agents.opencode').env { script = script, python = 'python3' }
local config = vim.json.decode(env.OPENCODE_CONFIG_CONTENT)
assert(config.plugin[1]:find('opencode-workspace-plugin.js', 1, true), 'OpenCode event plugin is missing')
print('branch plugin discovery: ok')
