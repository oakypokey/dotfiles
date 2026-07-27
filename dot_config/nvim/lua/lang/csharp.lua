local registry = require 'tooling.registry'

local function dotnet_root()
  local path = vim.api.nvim_buf_get_name(0)
  if path == '' then return vim.fn.getcwd() end

  local project = vim.fs.find(function(name) return name:match '%.csproj$' end, {
    path = path,
    upward = true,
    type = 'file',
  })[1]
  if project then return vim.fs.dirname(project) end

  local marker = vim.fs.find(
    function(name) return name:match '%.sln$' or name == 'global.json' or name == 'Directory.Build.props' or name == 'Directory.Build.targets' end,
    {
      path = path,
      upward = true,
      type = 'file',
    }
  )[1]

  return marker and vim.fs.dirname(marker) or vim.fn.getcwd()
end

registry.lsp_server('roslyn_ls', {
  filetypes = { 'cs' },
  mason = 'roslyn-language-server',
  root_markers = {
    '*.sln',
    '*.csproj',
    'global.json',
    'Directory.Build.props',
    'Directory.Build.targets',
  },
  settings = {
    ['csharp|background_analysis'] = {
      dotnet_analyzer_diagnostics_scope = 'openFiles',
      dotnet_compiler_diagnostics_scope = 'openFiles',
    },
  },
})

registry.format_on_save 'cs'
registry.treesitter 'c_sharp'

registry.dap_tool 'netcoredbg'
registry.dap_dependency 'dap_dll_autopicker'
registry.dap_setup(function(context)
  local dap = require 'dap'
  local netcoredbg = context.mason_package_path('netcoredbg', 'netcoredbg')

  if not netcoredbg and vim.fn.executable 'netcoredbg' ~= 1 then return end

  local netcoredbg_adapter = {
    type = 'executable',
    command = netcoredbg or 'netcoredbg',
    args = { '--interpreter=vscode' },
  }
  dap.adapters.coreclr = netcoredbg_adapter
  dap.adapters.netcoredbg = netcoredbg_adapter

  -- Netcoredbg advertises but rejects configurationDone on some releases.
  dap.listeners.before.event_initialized['netcoredbg_configuration_done'] = function(session)
    if session.config.type ~= 'coreclr' and session.config.type ~= 'netcoredbg' then return end
    session.capabilities.supportsConfigurationDoneRequest = false
  end

  local dap_utils = require 'dap.utils'
  local dotnet_configurations = {
    {
      type = 'coreclr',
      name = 'Launch: .NET application',
      request = 'launch',
      program = function() return require('dap-dll-autopicker').build_dll_path() end,
      cwd = dotnet_root,
    },
    {
      type = 'coreclr',
      name = 'Attach: .NET process',
      request = 'attach',
      processId = dap_utils.pick_process,
    },
  }

  for _, language in ipairs { 'cs', 'fsharp', 'vb' } do
    dap.configurations[language] = dotnet_configurations
  end
end)

registry.test_dependency 'neotest_vstest'
registry.test_adapter(function(context)
  local markers = { '*.csproj', '*.sln', 'global.json' }
  if not context.has_marker(markers) then return nil end
  return context.guarded_adapter(require 'neotest-vstest', markers)
end)
