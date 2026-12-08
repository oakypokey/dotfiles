if vim.env.NVIM_ROLE == 'parent' then
  require('workspace_poc').setup()
  return
end

require 'core.intro'
require 'core.foundation'
require 'core.keymaps'
require 'core.pack'
require 'plugins'

-- The line beneath this is called `modeline`. See `:help modeline`
-- vim: ts=2 sts=2 sw=2 et
