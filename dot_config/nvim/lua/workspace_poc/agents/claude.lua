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
  return { executable, '--settings', vim.json.encode { hooks = hooks } }
end

return M
