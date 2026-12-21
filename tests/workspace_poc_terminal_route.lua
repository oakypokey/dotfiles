local route = require('workspace_poc.terminal_route')
local socket = assert(vim.env.NVIM_WORKSPACE_TMUX_SOCKET)
local root = assert(vim.uv.fs_realpath(vim.env.WORKSPACE_POC_TEST_ROOT))
local item = { name = 'ws-similar-suffix', path = root .. '/one space' }

local function tmux(args)
  return vim.system(vim.list_extend({ 'tmux', '-L', socket }, args),
    { text = true, cwd = root .. '/two' }):wait(3000)
end

local function tmux_ok(args)
  local result = tmux(args)
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end

local target = '=' .. item.name .. ':'
tmux_ok { 'new-session', '-d', '-s', item.name, '-n', 'agent-codex', '-c', item.path }
tmux_ok { 'new-window', '-d', '-t', target, '-n', 'editor', '-c', item.path }
tmux_ok { 'set-option', '-t', target, '@workspace_path', item.path }
tmux_ok { 'set-option', '-w', '-t', target, '@workspace_agent_id', 'codex-ab12' }
local window = tmux_ok { 'display-message', '-p', '-t', target, '#{window_id}' }
local agent_pane = tmux_ok { 'display-message', '-p', '-t', target .. window, '#{pane_id}' }
local initial_width = assert(tonumber(tmux_ok { 'display-message', '-p', '-t', target, '#{pane_width}' }))

local function panes()
  local value = tmux_ok { 'display-message', '-p', '-t', target .. window, '#{window_panes}' }
  return tonumber(value)
end

assert(not route.route(tmux, { name = 'ws-similar', path = item.path }, 'split|term'),
  'a nonexistent workspace matched another session by prefix')
assert(not route.route(tmux, { name = item.name, path = root .. '/two' }, 'split|term'),
  'the agent window belongs to a different workspace path')
assert(panes() == 1, 'a rejected route still split the tmux window')

assert(route.route(tmux, item, 'vsplit|term') and panes() == 2, 'vertical route did not split the agent window')
local split_path = tmux_ok { 'display-message', '-p', '-t', target .. window, '#{pane_current_path}' }
assert(split_path == item.path, 'the new terminal inherited the caller directory: ' .. split_path)
local widths = tmux_ok { 'list-panes', '-t', target .. window, '-F', '#{pane_width}' }
assert(assert(tonumber(widths:match('^%d+'))) < initial_width, 'vertical route did not create side-by-side panes')
local split_pane = tmux_ok { 'display-message', '-p', '-t', target .. window, '#{pane_id}' }
assert(split_pane ~= agent_pane, 'new terminal was not selected')
assert(route.navigate(tmux, item, 'left'), 'could not navigate to the agent pane')
assert(tmux_ok { 'display-message', '-p', '-t', target .. window, '#{pane_id}' } == agent_pane,
  'left navigation did not focus the agent')
assert(route.close(tmux, item, 'q') and panes() == 1, '::q did not close the focused legacy agent pane')
assert(tmux_ok { 'display-message', '-p', '-t', target .. window, '#{pane_id}' } == split_pane,
  'closing a legacy agent also closed its neighboring terminal')
assert(tmux_ok { 'display-message', '-p', '-t', target .. window, '#{window_name}' }
  == 'terminal-' .. window:sub(2), 'surviving legacy terminal was not renamed')
assert(tmux_ok { 'display-message', '-p', '-t', target .. window, '#{@workspace_agent_id}' } == '',
  'surviving legacy terminal still advertises a closed agent')
assert(route.close(tmux, item, 'q'), '::q did not close the last legacy terminal pane')
assert(not (tmux_ok { 'list-windows', '-t', item.name, '-F', '#{window_id}' }):find(window, 1, true),
  'legacy terminal window remained after its last pane closed')
assert((tmux_ok { 'list-windows', '-t', item.name, '-F', '#{window_name}' }):find('editor', 1, true),
  'agent quit closed the workspace editor')

tmux_ok { 'new-window', '-t', target, '-n', 'agent-codex', '-c', item.path }
tmux_ok { 'set-option', '-w', '-t', target, '@workspace_agent_id', 'codex-ab12' }
window = tmux_ok { 'display-message', '-p', '-t', target, '#{window_id}' }
agent_pane = tmux_ok { 'display-message', '-p', '-t', target .. window, '#{pane_id}' }
assert(route.route(tmux, item, 'vsplit|term') and panes() == 2)
assert(route.close(tmux, item, 'q') and panes() == 1, '::q on a terminal split closed its agent window')
assert(tmux_ok { 'display-message', '-p', '-t', target .. window, '#{pane_id}' } == agent_pane,
  'closing a terminal split also closed the agent pane')
assert(route.route(tmux, item, 'vsplit|term') and panes() == 2)
assert(route.route(tmux, item, 'split | terminal') and panes() == 3, 'horizontal route did not split the agent window')

local linked_session = 'ws-linked'
tmux_ok { 'new-session', '-d', '-s', linked_session, '-n', 'editor' }
tmux_ok { 'link-window', '-s', target .. window, '-t', '=' .. linked_session .. ':' }
assert(not route.route(tmux, item, 'split|term'), 'a shared agent window was treated as belonging to one workspace')
local linked_handled, linked_warning = route.close(tmux, item, 'q')
assert(linked_handled and linked_warning, '::q in a linked agent window fell through to the editor')
assert(panes() == 3, 'routing into a shared window split it')
tmux_ok { 'kill-session', '-t', '=' .. linked_session }

tmux_ok { 'new-window', '-t', target, '-n', 'editor' }
assert(not route.route(tmux, item, 'vsplit|term'), 'the editor window was treated as an agent window')
assert(not route.close(tmux, item, 'q'), '::q from the editor was treated as an agent pane close')
assert(not route.navigate(tmux, item, 'left'), 'editor window was treated as an agent pane')
assert(panes() == 3, 'routing from the editor changed the agent window')

tmux_ok { 'new-window', '-t', target, '-n', 'agent-solo', '-c', item.path }
tmux_ok { 'set-option', '-w', '-t', target, '@workspace_agent_id', 'codex-solo' }
local solo = tmux_ok { 'display-message', '-p', '-t', target, '#{window_id}' }
assert(route.close(tmux, item, 'q'), '::q did not close the agent as the only pane')
assert(not (tmux_ok { 'list-windows', '-t', item.name, '-F', '#{window_id}' }):find(solo, 1, true),
  'solo agent window remained after ::q')
assert((tmux_ok { 'list-windows', '-t', item.name, '-F', '#{window_name}' }):find('editor', 1, true),
  'closing the solo agent also closed the editor')

local workspace_id = vim.fn.sha256(item.path):sub(1, 12)
local managed = { name = 'wa-' .. workspace_id .. '-codex-managed', path = item.path }
local sibling = 'wa-' .. workspace_id .. '-codex-sibling'
for _, session_name in ipairs { managed.name, sibling } do
  tmux_ok { 'new-session', '-d', '-s', session_name, '-n', 'agent-codex', '-c', item.path, 'sleep 30' }
  tmux_ok { 'set-option', '-t', session_name, '@workspace_path', item.path }
  tmux_ok { 'set-option', '-t', session_name, '@workspace_id', workspace_id }
  tmux_ok { 'set-option', '-t', session_name, '@workspace_agent_owner',
    session_name == managed.name and 'codex-managed' or 'codex-sibling' }
  tmux_ok { 'set-option', '-w', '-t', session_name .. ':', '@workspace_agent_id',
    session_name == managed.name and 'codex-managed' or 'codex-sibling' }
end
assert(route.route(tmux, managed, 'vsplit|term'), 'dedicated agent session did not accept a terminal split')
assert(route.close(tmux, managed, 'q'), '::q did not close the dedicated terminal split')
assert((tmux_ok { 'list-sessions', '-F', '#{session_name}' }):find(managed.name, 1, true),
  'closing a terminal split removed its agent session')
assert(route.route(tmux, managed, 'vsplit|term'))
assert(route.navigate(tmux, managed, 'left'), 'could not focus the dedicated agent pane')
assert(route.close(tmux, managed, 'q'), '::q did not close the dedicated agent session')
local surviving = tmux_ok { 'list-sessions', '-F', '#{session_name}' }
assert(not surviving:find(managed.name, 1, true) and surviving:find(sibling, 1, true)
  and surviving:find(item.name, 1, true), 'agent quit left its session or closed other sessions')
local missing = { name = managed.name, path = item.path }
local missing_handled, missing_warning = route.close(tmux, missing, 'q')
assert(missing_handled and missing_warning, '::q from a missing agent session fell through to the editor')
assert(not pcall(route.route, tmux, missing, 'split|term'),
  'a split from a missing agent session fell through to the editor')
tmux_ok { 'kill-session', '-t', '=' .. sibling }

local exited = 'wa-' .. workspace_id .. '-codex-exit'
local state_path = root .. '/exited-agent.json'
local environment = {
  'NVIM_WORKSPACE_AGENT_STATE=' .. state_path,
  'NVIM_WORKSPACE_AGENT_RUN_ID=integration-exit',
  'NVIM_WORKSPACE_AGENT_PROVIDER=codex',
  'NVIM_WORKSPACE_AGENT_ID=codex-exit',
  'NVIM_WORKSPACE_AGENT_TMUX_SESSION=' .. exited,
  'NVIM_WORKSPACE_TMUX_SOCKET=' .. socket,
  'NVIM_WORKSPACE_ID=' .. workspace_id,
  'NVIM_WORKSPACE_PATH=' .. item.path,
}
local command = { 'env' }
for _, value in ipairs(environment) do command[#command + 1] = vim.fn.shellescape(value) end
vim.list_extend(command, { vim.fn.shellescape(vim.fn.exepath('python3')),
  vim.fn.shellescape(vim.env.WORKSPACE_POC_TEST_SCRIPT), 'run', '--', '/usr/bin/true' })
tmux_ok { 'new-session', '-d', '-s', exited, '-n', 'agent-codex', '-c', item.path,
  'sleep 1; ' .. table.concat(command, ' ') }
tmux_ok { 'set-option', '-t', exited, '@workspace_path', item.path }
tmux_ok { 'set-option', '-t', exited, '@workspace_id', workspace_id }
tmux_ok { 'set-option', '-t', exited, '@workspace_agent_owner', 'codex-exit' }
tmux_ok { 'set-option', '-w', '-t', exited .. ':', '@workspace_agent_id', 'codex-exit' }
tmux_ok { 'new-window', '-d', '-t', exited, '-n', 'sidecar', '-c', item.path, 'sleep 30' }
assert(vim.wait(5000, function()
  return not (tmux_ok { 'list-sessions', '-F', '#{session_name}' }):find(exited, 1, true)
end, 50), 'an exited agent left its dedicated tmux session running')
local exited_state = vim.json.decode(table.concat(vim.fn.readfile(state_path), '\n'))
assert(exited_state.tmux_session == exited and not exited_state.running,
  'exited agent state did not retain session identity and final status')
assert((tmux_ok { 'list-sessions', '-F', '#{session_name}' }):find(item.name, 1, true),
  'normal agent exit removed the workspace editor session')

for _, command in ipairs { 'vsplit', 'split', 'vsplit|term extra', 'write', 'split|term | write' } do
  assert(not route.route(function() error('unexpected tmux command') end, item, command),
    'unrecognized command was routed: ' .. command)
end

tmux_ok { 'kill-session', '-t', '=' .. item.name }
print('workspace_poc terminal route: ok')
