-- Route terminal split commands into the active managed agent tmux window.
local M = {}

local function agent_window(tmux, item)
  if not item then return end
  local fields = '#{session_name}\t#{session_id}\t#{window_id}\t#{window_linked}\t#{@workspace_agent_id}\t#{@workspace_path}\t#{@workspace_agent_owner}'
  local function inspect(target)
    local result = tmux({ 'display-message', '-p', '-t', target, fields })
    if result.code ~= 0 then return end
    local line = (result.stdout or ''):gsub('\n$', '')
    local name, session_id, window, linked, agent, path, owner =
      line:match('^([^\t]+)\t(%$%d+)\t(@%d+)\t([01])\t([%w_-]+)\t([^\t]+)\t(.*)$')
    if name ~= item.name or linked ~= '0' then return end
    if path ~= item.path and vim.uv.fs_realpath(path) ~= item.path then return end
    if name:match('^wa%-') and (owner ~= agent or name ~= 'wa-' .. vim.fn.sha256(item.path):sub(1, 12) .. '-' .. agent) then return end
    return window, agent, session_id
  end

  local session = '=' .. item.name .. ':'
  local window, agent, session_id = inspect(session)
  if not window then return end
  local target = session .. window
  local checked_window, checked_agent, checked_session = inspect(target)
  if checked_window == window and checked_agent == agent and checked_session == session_id then
    return target, agent, session_id
  end
end

local function terminal_window(tmux, item)
  if not item then return end
  local session = '=' .. item.name .. ':'
  local result = tmux({ 'display-message', '-p', '-t', session,
    '#{session_name}\t#{window_id}\t#{window_linked}\t#{window_name}\t#{@workspace_path}' })
  if result.code ~= 0 then return end
  local name, window, linked, label, path = (result.stdout or ''):gsub('\n$', '')
    :match('^([^\t]+)\t(@%d+)\t([01])\t([^\t]+)\t(.+)$')
  if name == item.name and linked == '0' and label == 'terminal-' .. window:sub(2)
    and (path == item.path or vim.uv.fs_realpath(path) == item.path) then
    return session .. window
  end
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
  local target = agent_window(tmux, item) or terminal_window(tmux, item)
  if not target then
    if item.name:match('^wa%-') then error('agent session is unavailable or unverified') end
    return false
  end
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
  local target = agent_window(tmux, item) or terminal_window(tmux, item)
  if not target then return false end
  local result = tmux({ 'select-pane', flag, '-t', target })
  assert(result.code == 0, result.stderr)
  return true
end

function M.close(tmux, item, command)
  if not vim.tbl_contains({ 'q', 'quit' }, vim.trim(command):lower()) then return false end
  local target, agent, session_id = agent_window(tmux, item)
  local terminal = not target and terminal_window(tmux, item)
  target = target or terminal
  if not target then
    if not item then return false end
    if item.name:match('^wa%-') then
      return true, 'Agent session is unavailable or unverified; no editor command was sent'
    end
    local result = tmux({ 'display-message', '-p', '-t', '=' .. item.name .. ':', '#{@workspace_agent_id}' })
    if result.code == 0 and vim.trim(result.stdout or '') ~= '' then
      return true, 'Cannot close a pane in an unverified agent window'
    end
    return false
  end
  local result = tmux({ 'list-panes', '-t', target,
    '-F', '#{pane_id}\t#{pane_active}\t#{@workspace_aux_terminal}\t#{@workspace_agent_root}' })
  assert(result.code == 0, result.stderr)
  local active, oldest, count = nil, nil, 0
  for line in (result.stdout or ''):gmatch('[^\n]+') do
    local pane, selected, aux, root = line:match('^(%%%d+)\t([01])\t([^\t]*)\t(.*)$')
    assert(pane, 'invalid tmux pane data')
    count = count + 1
    local number = tonumber(pane:sub(2))
    if not oldest or number < oldest then oldest = number end
    if selected == '1' then active = { id = pane, number = number, aux = aux, root = root } end
  end
  assert(active, 'no active tmux pane')
  local closing_agent = agent and active.aux ~= '1' and (active.root == '1' or active.number == oldest)
  if closing_agent then
    if item.name:match('^wa%-') then
      result = tmux({ 'kill-session', '-t', session_id })
    elseif count > 1 then
      result = tmux({ 'rename-window', '-t', target, 'terminal-' .. target:match('@(%d+)$') })
      assert(result.code == 0, result.stderr)
      result = tmux({ 'set-option', '-wu', '-t', target, '@workspace_agent_id' })
      assert(result.code == 0, result.stderr)
      result = tmux({ 'kill-pane', '-t', active.id })
    else
      result = tmux({ 'kill-window', '-t', target })
    end
    assert(result.code == 0, result.stderr)
    return true
  end
  result = tmux({ 'kill-pane', '-t', active.id })
  assert(result.code == 0, result.stderr)
  return true
end

return M
