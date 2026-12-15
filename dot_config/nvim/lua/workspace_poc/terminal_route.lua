-- Route terminal split commands into the active managed agent tmux window.
local M = {}

local function agent_window(tmux, item)
  if not item then return end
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
  if not window then return end
  local target = session .. window
  local checked_window, checked_agent = inspect(target)
  if checked_window == window and checked_agent == agent then return target end
end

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
  local target = agent_window(tmux, item)
  if not target then return false end
  local orientation = direction == 'vertical' and '-h' or '-v'
  local result = tmux({ 'split-window', orientation, '-P', '-F', '#{pane_id}', '-t', target, '-c', item.path })
  assert(result.code == 0, result.stderr)
  local pane = vim.trim(result.stdout or '')
  assert(pane:match('^%%%d+$'), 'tmux did not return the new terminal pane')
  result = tmux({ 'set-option', '-p', '-t', pane, '@workspace_aux_terminal', '1' })
  assert(result.code == 0, result.stderr)
  return true
end

function M.navigate(tmux, item, direction)
  local flags = { left = '-L', right = '-R', up = '-U', down = '-D' }
  local flag = flags[direction]
  if not flag then return false end
  local target = agent_window(tmux, item)
  if not target then return false end
  local result = tmux({ 'select-pane', flag, '-t', target })
  assert(result.code == 0, result.stderr)
  return true
end

function M.close(tmux, item, command)
  if not vim.tbl_contains({ 'q', 'quit' }, vim.trim(command):lower()) then return false end
  local target = agent_window(tmux, item)
  if not target then
    if not item then return false end
    local result = tmux({ 'display-message', '-p', '-t', '=' .. item.name .. ':', '#{@workspace_agent_id}' })
    if result.code == 0 and vim.trim(result.stdout or '') ~= '' then
      return true, 'Cannot close a pane in an unverified agent window'
    end
    return false
  end
  local result = tmux({ 'list-panes', '-t', target, '-F', '#{pane_id}\t#{pane_active}\t#{@workspace_aux_terminal}' })
  assert(result.code == 0, result.stderr)
  local active, oldest
  for line in (result.stdout or ''):gmatch('[^\n]+') do
    local pane, selected, aux = line:match('^(%%%d+)\t([01])\t(.*)$')
    assert(pane, 'invalid tmux pane data')
    local number = tonumber(pane:sub(2))
    if not oldest or number < oldest then oldest = number end
    if selected == '1' then active = { id = pane, number = number, aux = aux } end
  end
  assert(active, 'no active tmux pane')
  if active.aux ~= '1' and active.number == oldest then
    return true, 'The agent pane is active; focus a terminal split before ::q'
  end
  result = tmux({ 'kill-pane', '-t', active.id })
  assert(result.code == 0, result.stderr)
  return true
end

return M
