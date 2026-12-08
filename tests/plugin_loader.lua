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
print('branch plugin discovery: ok')
