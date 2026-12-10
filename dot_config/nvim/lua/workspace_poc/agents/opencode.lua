local M = {}

function M.command()
  local executable = vim.fn.exepath('opencode')
  assert(executable ~= '', 'OpenCode CLI is not installed')
  return { executable }
end

function M.env(context)
  local current = vim.env.OPENCODE_CONFIG_CONTENT or '{}'
  local ok, config = pcall(vim.json.decode, current)
  assert(ok and type(config) == 'table', 'OPENCODE_CONFIG_CONTENT is not valid JSON')
  local plugins = config.plugin or {}
  assert(type(plugins) == 'table', 'OpenCode plugin config must be a list')
  local path = vim.fs.joinpath(vim.fs.dirname(context.script), 'opencode-workspace-plugin.js')
  plugins[#plugins + 1] = vim.uri_from_fname(path)
  config.plugin = plugins
  if context.editor_mcp then
    config.mcp = config.mcp or {}
    config.mcp.workspace_editor = { type = 'local', command = context.editor_mcp, enabled = true }
  end
  return {
    OPENCODE_CONFIG_CONTENT = vim.json.encode(config),
    NVIM_WORKSPACE_AGENT_SCRIPT = context.script,
    NVIM_WORKSPACE_AGENT_PYTHON = context.python,
  }
end

return M
