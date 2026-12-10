-- Route terminal split commands into the active managed agent tmux window.
local M = {}

local function terminal_split(command)
  local normalized = vim.trim(command):lower():gsub('%s+', ' '):gsub('%s*|%s*', '|')
  local vertical = normalized == 'vsplit|term' or normalized == 'vertical split|term'
    or normalized == 'vsplit|terminal' or normalized == 'vertical split|terminal'
  local horizontal = normalized == 'split|term' or normalized == 'split|terminal'
  if vertical then return 'vertical' end
  if horizontal then return 'horizontal' end
end

function M.route(tmux, item, command)
  local direction = terminal_split(command)
  if not direction or not item then return false end

  local fields = '#{session_name}\t#{window_id}\t#{window_linked}\t#{@workspace_agent_id}\t#{@workspace_path}'
  local function inspect(target)
    local result = tmux({ 'display-message', '-p', '-t', target, fields })
    if result.code ~= 0 then return end
    local line = (result.stdout or ''):gsub('\n$', '')
    local name, window, linked, agent, path = line:match('^([^\t]+)\t(@%d+)\t([01])\t([%w_-]+)\t(.+)$')
    if name ~= item.name or linked ~= '0' then return end
    if path ~= item.path and vim.uv.fs_realpath(path) ~= item.path then return end
    return window, agent
  end

  local session = '=' .. item.name .. ':'
  local window, agent = inspect(session)
  if not window then return false end
  local target = session .. window
  local checked_window, checked_agent = inspect(target)
  if checked_window ~= window or checked_agent ~= agent then return false end

  local orientation = direction == 'vertical' and '-h' or '-v'
  local result = tmux({ 'split-window', orientation, '-t', target, '-c', item.path })
  assert(result.code == 0, result.stderr)
  return true
end

return M
