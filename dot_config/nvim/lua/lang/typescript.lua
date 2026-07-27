local registry = require 'tooling.registry'
local js_project = require 'util.js_project'

local filetypes = { 'javascript', 'javascriptreact', 'typescript', 'typescriptreact' }

local function reuse_same_root(name)
  return function(client, config) return client.name == name and js_project.same_root(client.root_dir, config.root_dir) end
end

local function start_js_lsp(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.tbl_contains(filetypes, vim.bo[bufnr].filetype) then return end

  local project = js_project.find(bufnr)
  if not project then return end

  local server = project.kind == 'deno' and 'denols' or 'vtsls'
  local config = vim.lsp.config[server]
  if not config then return end

  config = vim.deepcopy(config)
  config.name = server
  config.root_dir = project.root
  config.reuse_client = reuse_same_root(server)
  vim.lsp.start(config, { bufnr = bufnr })
end

local js_lsp_group = vim.api.nvim_create_augroup('js-project-lsp', { clear = true })
vim.api.nvim_create_autocmd({ 'FileType', 'BufEnter' }, {
  group = js_lsp_group,
  callback = function(event)
    vim.schedule(function() start_js_lsp(event.buf) end)
  end,
})

vim.schedule(function()
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    start_js_lsp(bufnr)
  end
end)

registry.lsp_server('vtsls', {
  mason = 'vtsls',
  cmd = { 'vtsls', '--stdio' },
  filetypes = filetypes,
  manual_start = true,
  workspace_required = true,
  root_dir = function(bufnr, on_dir)
    local project = js_project.find(bufnr)
    if not project or project.kind == 'deno' then return end

    on_dir(project.root)
  end,
  reuse_client = reuse_same_root 'vtsls',
  single_file_support = false,
})

registry.lsp_server('denols', {
  mason = 'deno',
  cmd = { 'deno', 'lsp' },
  filetypes = filetypes,
  manual_start = true,
  workspace_required = true,
  root_dir = function(bufnr, on_dir)
    local project = js_project.find(bufnr)
    if not project or project.kind ~= 'deno' then return end

    on_dir(project.root)
  end,
  reuse_client = reuse_same_root 'denols',
  single_file_support = false,
})

registry.treesitter { 'javascript', 'typescript', 'tsx' }

registry.dap_tool 'js-debug-adapter'
registry.dap_setup(function(context)
  local dap = require 'dap'
  local dap_utils = require 'dap.utils'
  local js_debug_adapter = context.mason_package_path('js-debug-adapter', 'js-debug/src/dapDebugServer.js')
  local function project_root()
    local project = js_project.find(0)
    return project and project.root or vim.fn.getcwd()
  end

  if js_debug_adapter then
    local adapter = {
      type = 'server',
      host = 'localhost',
      port = '${port}',
      executable = {
        command = 'node',
        args = { js_debug_adapter, '${port}' },
      },
    }
    dap.adapters['pwa-node'] = adapter
    dap.adapters['pwa-chrome'] = vim.deepcopy(adapter)
  elseif vim.fn.executable 'js-debug-adapter' == 1 then
    local adapter = {
      type = 'executable',
      command = 'js-debug-adapter',
    }
    dap.adapters['pwa-node'] = adapter
    dap.adapters['pwa-chrome'] = vim.deepcopy(adapter)
  end

  local node_configurations = {
    {
      type = 'pwa-node',
      request = 'launch',
      name = 'Launch: current file with Node',
      program = '${file}',
      cwd = project_root,
      console = 'integratedTerminal',
      internalConsoleOptions = 'neverOpen',
      sourceMaps = true,
    },
    {
      type = 'pwa-node',
      request = 'attach',
      name = 'Attach: Node process',
      processId = dap_utils.pick_process,
      cwd = project_root,
      internalConsoleOptions = 'neverOpen',
      sourceMaps = true,
    },
  }

  local runtime_configurations = {
    {
      type = 'pwa-node',
      request = 'launch',
      name = 'Launch: current file with Bun (experimental)',
      runtimeExecutable = 'bun',
      runtimeArgs = { 'run' },
      program = '${file}',
      cwd = project_root,
      console = 'integratedTerminal',
      internalConsoleOptions = 'neverOpen',
      sourceMaps = true,
    },
    {
      type = 'pwa-node',
      request = 'launch',
      name = 'Launch: current file with tsx',
      runtimeExecutable = context.local_or_global_command('tsx', project_root),
      program = '${file}',
      cwd = project_root,
      console = 'integratedTerminal',
      internalConsoleOptions = 'neverOpen',
      sourceMaps = true,
    },
    {
      type = 'pwa-node',
      request = 'launch',
      name = 'Launch: current file with ts-node',
      runtimeExecutable = context.local_or_global_command('ts-node', project_root),
      program = '${file}',
      cwd = project_root,
      console = 'integratedTerminal',
      internalConsoleOptions = 'neverOpen',
      sourceMaps = true,
    },
    {
      type = 'pwa-node',
      request = 'launch',
      name = 'Launch: current file with Deno',
      runtimeExecutable = 'deno',
      runtimeArgs = { 'run', '-A', '--inspect-brk' },
      runtimeVersion = 'deno',
      program = '${file}',
      cwd = project_root,
      console = 'integratedTerminal',
      internalConsoleOptions = 'neverOpen',
      sourceMaps = true,
    },
    {
      type = 'pwa-node',
      request = 'attach',
      name = 'Attach: Deno inspector',
      address = '127.0.0.1',
      port = 9229,
      cwd = project_root,
      internalConsoleOptions = 'neverOpen',
      sourceMaps = true,
    },
  }

  local browser_configurations = {
    {
      type = 'pwa-chrome',
      request = 'launch',
      name = 'Launch Vite in Chrome',
      url = vim.env.VITE_URL or 'http://localhost:5173',
      cwd = project_root,
      webRoot = project_root,
      sourceMaps = true,
    },
    {
      type = 'pwa-chrome',
      request = 'attach',
      name = 'Attach to Chrome',
      port = 9222,
      cwd = project_root,
      webRoot = project_root,
      sourceMaps = true,
    },
  }

  for _, language in ipairs { 'javascript', 'javascriptreact' } do
    dap.configurations[language] = vim.deepcopy(node_configurations)
    vim.list_extend(dap.configurations[language], vim.deepcopy(runtime_configurations))
  end

  for _, language in ipairs { 'typescript', 'typescriptreact' } do
    dap.configurations[language] = vim.deepcopy(node_configurations)
    vim.list_extend(dap.configurations[language], vim.deepcopy(runtime_configurations))
  end

  for _, language in ipairs { 'javascriptreact', 'typescriptreact' } do
    vim.list_extend(dap.configurations[language], vim.deepcopy(browser_configurations))
  end
end)

registry.test_dependency 'neotest_jest'
registry.test_dependency 'neotest_vitest'
registry.test_dependency 'neotest_bun'
registry.test_dependency 'neotest_deno'

local deno_markers = js_project.markers.deno
local bun_markers = js_project.markers.bun
local vitest_markers = vim.list_extend(vim.deepcopy(js_project.markers.vitest), js_project.markers.vite)
local jest_markers = js_project.markers.jest
local js_markers = vim.list_extend(vim.list_extend(vim.list_extend({}, deno_markers), bun_markers), vim.list_extend(vim.deepcopy(jest_markers), vitest_markers))

registry.test_adapter(function(context)
  if not context.has_marker(jest_markers) then return nil end
  return context.guarded_adapter(
    require 'neotest-jest' {
      jestCommand = function()
        local root = context.nearest_root(context.current_path(), jest_markers)
        local manager = js_project.package_manager(root)
        if manager == 'pnpm' then return 'pnpm test --' end
        if manager == 'bun' then return 'bun x jest' end
        if manager == 'yarn' then return 'yarn test' end
        return 'npm test --'
      end,
      cwd = function(path) return context.nearest_root(path or context.current_path(), jest_markers) or vim.fn.getcwd() end,
    },
    jest_markers
  )
end)

registry.test_adapter(function(context)
  if not context.has_marker(vitest_markers) then return nil end
  return context.guarded_adapter(require 'neotest-vitest', vitest_markers)
end)

registry.test_adapter(function(context)
  if not context.has_marker(bun_markers) then return nil end
  return context.guarded_adapter(require 'neotest-bun' { test_command = 'bun test' }, bun_markers)
end)

registry.test_adapter(function(context)
  if not context.has_marker(deno_markers) then return nil end
  return context.guarded_adapter(
    require 'neotest-deno' {
      dap_adapter = 'pwa-node',
      root_files = deno_markers,
    },
    deno_markers
  )
end)

registry.test_adapter(function(context)
  context.filetype_markers.javascript = js_markers
  context.filetype_markers.javascriptreact = js_markers
  context.filetype_markers.typescript = js_markers
  context.filetype_markers.typescriptreact = js_markers
end)
