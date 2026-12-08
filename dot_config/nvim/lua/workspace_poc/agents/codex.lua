local M = {}

local events = {
  'SessionStart',
  'UserPromptSubmit',
  'PermissionRequest',
  'PostToolUse',
  'Stop',
  'Interrupt',
  'SessionEnd',
  'SubagentStart',
  'SubagentStop',
}

function M.command(context)
  local executable = vim.fn.exepath('codex')
  assert(executable ~= '', 'Codex CLI is not installed')
  local hook_command = vim.fn.shellescape(context.python) .. ' ' .. vim.fn.shellescape(context.script) .. ' hook'
  local args = { executable, '--enable', 'hooks' }
  for _, event in ipairs(events) do
    local hook = '[{hooks=[{type="command",command=' .. vim.json.encode(hook_command) .. ',timeout=3}]}]'
    vim.list_extend(args, { '-c', 'hooks.' .. event .. '=' .. hook })
  end
  return args
end

return M
