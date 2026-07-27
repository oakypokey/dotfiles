local env = require 'lang.python.env'
local registry = require 'tooling.registry'

local python_markers = {
  'pyproject.toml',
  'setup.py',
  'setup.cfg',
  'tox.ini',
  'pytest.ini',
}

local function python_root()
  local path = vim.api.nvim_buf_get_name(0)
  if path == '' then return vim.fn.getcwd() end

  local marker = vim.fs.find(python_markers, {
    path = path,
    upward = true,
    type = 'file',
  })[1]

  return marker and vim.fs.dirname(marker) or vim.fn.getcwd()
end

registry.lsp_server('basedpyright', {
  before_init = function() env.sync(true) end,
  settings = {
    basedpyright = {
      analysis = {
        diagnosticMode = 'openFilesOnly',
      },
    },
  },
})

registry.lsp_server('ruff', {
  before_init = function() env.sync(true) end,
  on_attach = function(client)
    client.server_capabilities.diagnosticProvider = false
    client.server_capabilities.hoverProvider = false
  end,
})

registry.linter('python', 'ruff')
registry.formatter('python', 'ruff_format', { mason = 'ruff' })
registry.format_on_save 'python'
registry.treesitter 'python'

registry.dap_tool 'debugpy'
registry.dap_dependency 'dap_python'
registry.dap_setup(function(context)
  local dap = require 'dap'
  local debugpy_python = context.mason_package_path('debugpy', 'venv/bin/python')

  require('dap-python').setup(debugpy_python or 'python3')
  require('dap-python').resolve_python = env.python

  dap.configurations.python = {
    {
      type = 'python',
      name = 'Launch: current Python file',
      request = 'launch',
      program = '${file}',
      cwd = python_root,
      pythonPath = env.python,
      console = 'integratedTerminal',
      justMyCode = false,
    },
    {
      type = 'python',
      name = 'Launch: Python module',
      request = 'launch',
      module = function()
        local module = vim.fn.input 'Python module: '
        return module ~= '' and module or nil
      end,
      cwd = python_root,
      pythonPath = env.python,
      console = 'integratedTerminal',
      justMyCode = false,
    },
    {
      type = 'python',
      name = 'Attach: debugpy server',
      request = 'attach',
      connect = function()
        local host = vim.fn.input('Debugpy host: ', '127.0.0.1')
        local port = tonumber(vim.fn.input('Debugpy port: ', '5678'))
        if not port then error 'Debugpy port must be numeric' end
        return { host = host, port = port }
      end,
      justMyCode = false,
    },
  }
end)

registry.test_dependency 'neotest_python'
registry.test_adapter(function(context)
  if not context.has_marker(python_markers) then return nil end
  return context.guarded_adapter(
    require 'neotest-python' {
      runner = 'pytest',
      dap = { justMyCode = false },
      args = { '-q' },
    },
    python_markers
  )
end)
