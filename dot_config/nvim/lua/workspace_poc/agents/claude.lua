local M = {}

local events = {
  'SessionStart', 'UserPromptSubmit', 'PermissionRequest', 'PostToolUse',
  'Stop', 'SessionEnd', 'SubagentStart', 'SubagentStop',
}

function M.command(context)
  local executable = vim.fn.exepath('claude')
  assert(executable ~= '', 'Claude Code CLI is not installed')
  local hook_command = vim.fn.shellescape(context.python) .. ' ' .. vim.fn.shellescape(context.script) .. ' hook'
  local hooks = {}
  for _, event in ipairs(events) do
    hooks[event] = { { hooks = { { type = 'command', command = hook_command, timeout = 3 } } } }
  end
  local args = { executable, '--settings', vim.json.encode { hooks = hooks } }
  if context.editor_mcp then
    local command = vim.list_slice(context.editor_mcp, 2)
    vim.list_extend(args, { '--mcp-config', vim.json.encode {
      mcpServers = { workspace_editor = { type = 'stdio', command = context.editor_mcp[1], args = command } },
    } })
  end
  return args
end

return M
