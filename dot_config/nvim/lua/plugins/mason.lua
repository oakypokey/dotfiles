local repo = require 'tooling.repos'
local registry = require 'tooling.registry'

return repo.spec('mason', {
  dependencies = {
    repo.spec 'mason_tool_installer',
  },
  config = function()
    require('mason').setup {}
    require('mason-tool-installer').setup {
      ensure_installed = registry.mason.tools,
      run_on_start = true,
      start_delay = 0,
    }
  end,
})
