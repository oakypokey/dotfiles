local root = assert(vim.env.WORKSPACE_POC_TEST_ROOT)
local stage = assert(vim.env.WORKSPACE_POC_TEST_STAGE)
local first = root .. '/one space'
local second = root .. '/two'
local other = root .. '/other project'

local function sidebar_contains(buf, needle)
  for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:find(needle, 1, true) then return true end
  end
  return false
end

local function sidebar_status(buf, needle, group)
  local namespace = assert(vim.api.nvim_get_namespaces().workspace_poc_sidebar)
  local marks = vim.api.nvim_buf_get_extmarks(buf, namespace, 0, -1, { details = true })
  for index, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:find(needle, 1, true) then
      for _, mark in ipairs(marks) do
        if mark[2] == index - 1 and mark[4].hl_group == group then
          local column = assert(line:find('◆', 1, true)) - 1
          assert(mark[3] == column and mark[4].end_col == column + #'◆',
            'agent status highlight extends beyond its symbol')
          return true
        end
      end
    end
  end
  return false
end

local function add(path)
  vim.cmd('WorkspacePocAdd ' .. vim.fn.fnameescape(path))
end

local function child(path, code)
  local id = vim.fn.sha256(assert(vim.uv.fs_realpath(path))):sub(1, 12)
  local socket = root .. '/sockets/' .. id .. '.sock'
  assert(vim.wait(5000, function() return vim.uv.fs_stat(socket) ~= nil end, 50), 'missing child socket: ' .. socket)
  local channel = assert(vim.fn.sockconnect('pipe', socket, { rpc = true }))
  assert(channel > 0, 'cannot connect to child: ' .. socket)
  local ok, result = pcall(vim.rpcrequest, channel, 'nvim_exec_lua', code, {})
  vim.fn.chanclose(channel)
  assert(ok, result)
  return result
end

local function inspect(path)
  return child(path, [[return { pid = vim.fn.getpid(), cwd = vim.fn.getcwd(),
    modified = vim.bo.modified, line = vim.api.nvim_buf_get_lines(0, 0, 1, false)[1],
    config = vim.g.workspace_poc_test_config }]])
end

if stage == 'create' then
  local manager = require('workspace_poc')
  assert(vim.o.laststatus == 0, 'parent status line is visible')
  local sidebar
  local viewport_win
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
    if name == 'workspace-poc://sidebar' then sidebar = win else viewport_win = win end
  end
  assert(sidebar and viewport_win, 'parent layout is incomplete')
  assert(vim.api.nvim_win_get_position(sidebar)[2] == 0, 'sidebar is not on the left')
  assert(vim.api.nvim_win_get_position(viewport_win)[2] > 0, 'viewport is not on the right')
  assert(vim.api.nvim_win_get_width(sidebar) == 28, 'sidebar width is wrong')
  add(first)
  local managed_mouse = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'show-options', '-gqv', 'mouse' }, { text = true }):wait(3000)
  assert(managed_mouse.code == 0 and vim.trim(managed_mouse.stdout) == 'on',
    'managed tmux server did not enable pane selection by mouse')
  local one = child(first, [[
    vim.cmd.enew()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'unsaved work survives' })
    return vim.fn.getpid()
  ]])
  assert(inspect(first).config == true, 'child did not load the configured init.lua')
  vim.cmd.stopinsert()
  vim.api.nvim_set_current_win(sidebar)
  local expanded_viewport_width = vim.api.nvim_win_get_width(viewport_win)
  manager.toggle_sidebar()
  assert(vim.api.nvim_win_get_width(sidebar) == 3, 'sidebar did not fold to a rail')
  assert(vim.api.nvim_win_get_width(viewport_win) > expanded_viewport_width, 'child viewport did not widen')
  assert(vim.api.nvim_get_current_win() == viewport_win, 'fold did not focus the child')
  local rail = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(sidebar), 0, -1, false)
  assert(#rail == 1 and rail[1]:find('›', 1, true), 'expand button is missing')
  manager.toggle_sidebar()
  assert(vim.api.nvim_win_get_width(sidebar) == 28, 'sidebar did not expand')
  assert(vim.api.nvim_win_get_width(viewport_win) == expanded_viewport_width, 'child viewport did not restore')
  assert(inspect(first).pid == one, 'folding restarted the child')
  vim.cmd.stopinsert()
  vim.api.nvim_set_current_win(sidebar)
  manager.focus_viewport()
  assert(vim.api.nvim_get_current_win() == viewport_win, 'viewport focus failed')
  add(second)
  add(other)
  local sidebar_buf = vim.api.nvim_win_get_buf(sidebar)
  assert(vim.wait(3000, function()
    return sidebar_contains(sidebar_buf, '2 projects · 3 spaces')
      and sidebar_contains(sidebar_buf, 'feature-two')
      and sidebar_contains(sidebar_buf, '▾ other project')
  end, 25), 'background worktree discovery did not finish')
  local sidebar_lines = vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)
  local project_count = 0
  local main_count = 0
  local feature_count = 0
  for _, line in ipairs(sidebar_lines) do
    if line:find('one space', 1, true) then project_count = project_count + 1 end
    if line:find('main', 1, true) then main_count = main_count + 1 end
    if line:find('feature-two', 1, true) then feature_count = feature_count + 1 end
  end
  assert(project_count == 1 and main_count == 2 and feature_count == 1,
    'Git worktrees are not grouped under one project')
  assert(vim.tbl_contains(sidebar_lines, '  ▾ other project'), 'independent Git project is missing')
  assert(vim.tbl_contains(sidebar_lines, '  2 projects · 3 spaces'), 'sidebar summary is missing')
  assert(vim.wo[sidebar].cursorline, 'sidebar selection is not highlighted')
  local third = root .. '/three'
  local fourth = root .. '/four'
  local created = manager.create_worktree(first, 'feature-three', third, { new_branch = true })
  assert(created == third and vim.uv.fs_stat(third), 'new branch worktree was not created')
  local git = vim.system({ 'git', '-C', third, 'symbolic-ref', '--short', 'HEAD' }, { text = true }):wait()
  assert(git.code == 0 and vim.trim(git.stdout) == 'feature-three', 'new worktree has wrong branch')
  local branch = vim.system({ 'git', '-C', first, 'branch', 'feature-four' }, { text = true }):wait()
  assert(branch.code == 0, branch.stderr)
  created = manager.create_worktree(first, 'feature-four', fourth, { new_branch = false })
  assert(created == fourth and vim.uv.fs_stat(fourth), 'existing branch worktree was not created')
  local invalid = pcall(manager.create_worktree, first, 'bad..branch', root .. '/invalid', { new_branch = true })
  assert(not invalid and not vim.uv.fs_stat(root .. '/invalid'), 'invalid branch was accepted')
  local occupied = pcall(manager.create_worktree, first, 'feature-five', second, { new_branch = true })
  local no_branch = vim.system({ 'git', '-C', first, 'show-ref', '--quiet', '--verify',
    'refs/heads/feature-five' }):wait()
  assert(not occupied and vim.uv.fs_stat(second) and no_branch.code ~= 0, 'existing path was overwritten')
  local checked_out = pcall(manager.create_worktree, first, 'main', root .. '/checked-out', { new_branch = false })
  assert(not checked_out and not vim.uv.fs_stat(root .. '/checked-out'), 'checked-out branch was reused')
  local worktrees = vim.system({ 'git', '-C', first, 'worktree', 'list', '--porcelain' }, { text = true }):wait()
  assert(worktrees.code == 0 and worktrees.stdout:find(third, 1, true) and worktrees.stdout:find(fourth, 1, true),
    'created worktrees missing from Git')
  local two = inspect(second)
  assert(two.pid ~= one, 'children share a process')
  assert(two.cwd == assert(vim.uv.fs_realpath(second)), 'second cwd mismatch')
  assert(inspect(other).pid ~= one, 'independent project shares a child')
  add(first)
  local again = inspect(first)
  assert(again.pid == one, 'switch restarted first child')
  assert(again.modified and again.line == 'unsaved work survives', 'unsaved buffer lost')
  local terminal_count = 0
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == 'terminal' then
      terminal_count = terminal_count + 1
      assert(vim.fn.jobwait({ vim.b[buf].terminal_job_id }, 0)[1] == -1, 'tmux attachment exited')
    end
  end
  assert(terminal_count == 1, 'viewport left stale tmux clients')
  local id = vim.fn.sha256(assert(vim.uv.fs_realpath(first))):sub(1, 12)
  local function pane_width()
    local result = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
      'display-message', '-p', '-t', 'ws-' .. id, '#{pane_width}' }, { text = true }):wait()
    assert(result.code == 0, result.stderr)
    return tonumber(result.stdout)
  end
  local before = pane_width()
  local viewport
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.bo[vim.api.nvim_win_get_buf(win)].buftype == 'terminal' then viewport = win end
  end
  assert(viewport, 'missing terminal viewport')
  vim.api.nvim_win_set_width(viewport, vim.api.nvim_win_get_width(viewport) + 8)
  assert(vim.wait(2000, function() return pane_width() ~= before end, 50), 'tmux did not resize with viewport')
  manager.register_agent_provider('fake', {
    command = function(context)
      return { context.python, '-c', 'import time; time.sleep(30)' }
    end,
  })
  local agent_item = { id = id, name = 'ws-' .. id, path = assert(vim.uv.fs_realpath(first)) }
  local agent_manager = require('workspace_poc.agents')
  local first_agent = agent_manager.start(agent_item, 'fake')
  local second_agent = agent_manager.start(agent_item, 'fake')
  assert(first_agent ~= second_agent, 'agent sessions share an ID')
  assert(vim.wait(2000, function() return #agent_manager.list(agent_item) == 2 end, 25),
    'multiple agents of one provider were not listed')
  manager.register_agent_provider('fast-exit', { command = function() return { '/usr/bin/true' } end })
  local fast_id = agent_manager.start(agent_item, 'fast-exit', 'fast')
  assert(vim.wait(3000, function()
    local result = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
      'list-sessions', '-F', '#{session_name}' }, { text = true }):wait()
    return result.code == 0 and not result.stdout:find('wa-' .. id .. '-' .. fast_id, 1, true)
  end, 25), 'quickly exiting agent left its own session running')
  local other_id = vim.fn.sha256(assert(vim.uv.fs_realpath(other))):sub(1, 12)
  local function active_window(workspace_id)
    local result = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
      'display-message', '-p', '-t', 'ws-' .. workspace_id, '#{window_name}' }, { text = true }):wait()
    assert(result.code == 0, result.stderr)
    return vim.trim(result.stdout)
  end
  local function attached_session()
    local result = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
      'list-clients', '-F', '#{client_session}' }, { text = true }):wait()
    assert(result.code == 0, result.stderr)
    return vim.trim(result.stdout)
  end
  assert(vim.wait(3000, function()
    return sidebar_contains(sidebar_buf, 'fake: #' .. first_agent:sub(-4))
  end, 25), 'background agent window discovery did not finish')
  local function click_sidebar(needle, after)
    local line
    local passed = after == nil
    for index, value in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
      if passed and value:find(needle, 1, true) then line = index; break end
      if after and value:find(after, 1, true) then passed = true end
    end
    assert(line, 'missing sidebar row: ' .. needle)
    local callback
    for _, mapping in ipairs(vim.api.nvim_get_keymap('n')) do
      if mapping.lhs == '<LeftMouse>' then callback = mapping.callback; break end
    end
    assert(callback, 'mouse handler is missing')
    local original = vim.fn.getmousepos
    vim.fn.getmousepos = function() return { winid = sidebar, line = line } end
    local result = callback()
    vim.fn.getmousepos = original
    assert(result == '', 'sidebar click was forwarded to the child')
    assert(vim.wait(2000, function()
      return vim.api.nvim_win_get_cursor(sidebar)[1] == line
    end, 25), 'sidebar click did not select row: ' .. needle)
    vim.wait(50)
  end
  click_sidebar('[a] Add')
  assert(vim.api.nvim_get_current_win() == sidebar, 'sidebar click did not focus parent')
  click_sidebar('main', 'other project')
  assert(vim.api.nvim_get_current_win() == viewport, 'workspace click did not focus child')
  assert(active_window(other_id) == 'editor', 'workspace click did not select its editor')
  assert(attached_session() == 'ws-' .. other_id,
    'workspace click did not attach the correct project')
  click_sidebar('fake: #' .. first_agent:sub(-4))
  assert(attached_session() == 'wa-' .. id .. '-' .. first_agent,
    'agent click did not attach its dedicated tmux session')
  assert(active_window(id) == 'editor', 'agent click changed the workspace editor window')
  click_sidebar('fake: #' .. second_agent:sub(-4))
  assert(attached_session() == 'wa-' .. id .. '-' .. second_agent,
    'switching agents did not attach the second dedicated session')
  click_sidebar('fake: #' .. first_agent:sub(-4))
  assert(attached_session() == 'wa-' .. id .. '-' .. first_agent,
    'switching back did not reattach the first agent session')
  local original_buf = child(first, [[
    local original = vim.api.nvim_get_current_buf()
    local buffer = vim.api.nvim_create_buf(true, false)
    vim.bo[buffer].bufhidden = 'hide'
    vim.api.nvim_buf_set_name(buffer, vim.fs.joinpath(vim.fn.getcwd(), 'selection test.txt'))
    vim.api.nvim_win_set_buf(0, buffer)
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, { 'one two' })
    vim.api.nvim_win_set_cursor(0, { 1, 4 })
    vim.cmd('normal! v2l')
    return original
  ]])
  local function editor_command(directory, socket_id)
    return { vim.v.progpath, '--clean', '-l',
      vim.env.WORKSPACE_POC_TEST_CONFIG .. '/scripts/workspace-context-mcp.lua',
      vim.env.NVIM_WORKSPACE_TMUX_SOCKET, directory, root .. '/sockets/' .. socket_id .. '.sock' }
  end
  local function context_request(command)
    local options = { text = true, stdin = vim.json.encode {
      jsonrpc = '2.0', id = 1, method = 'tools/call', params = { name = 'editor_context' },
    } .. '\n' }
    local result = vim.system(command, options):wait(3500)
    assert(result.code == 0, result.stderr)
    return vim.json.decode(result.stdout).result
  end
  local function context_call(directory, socket_id)
    return context_request(editor_command(directory, socket_id))
  end
  local directory = assert(vim.uv.fs_realpath(first))
  local selected_context = context_call(directory, id)
  assert(not selected_context.isError, selected_context.content[1].text)
  local selected_file = vim.json.decode(selected_context.content[1].text)
  assert(selected_file.file == directory .. '/selection test.txt' and selected_file.modified,
    'agent did not receive the workspace editor file')
  assert(selected_file.selection_active and selected_file.selection.text == 'two'
    and selected_file.selection.mode == 'character',
    'agent did not receive the current unsaved Visual selection')
  for _, provider in ipairs { 'claude', 'codex' } do
    local result = vim.system({ 'python3', vim.env.WORKSPACE_POC_TEST_SCRIPT, 'hook' }, {
      text = true,
      stdin = vim.json.encode { hook_event_name = 'UserPromptSubmit', prompt = 'private prompt text' },
      env = {
        NVIM_WORKSPACE_AGENT_STATE = root .. '/test-editor-context-state.json',
        NVIM_WORKSPACE_AGENT_RUN_ID = 'editor-context-test',
        NVIM_WORKSPACE_AGENT_PROVIDER = provider,
        NVIM_WORKSPACE_EDITOR_COMMAND = vim.json.encode(editor_command(directory, id)),
      },
    }):wait(3500)
    assert(result.code == 0, result.stderr)
    local snapshot = vim.json.decode(result.stdout).hookSpecificOutput.additionalContext
    assert(snapshot:find('selection test.txt', 1, true) and snapshot:find('"selection_active":true', 1, true),
      provider .. ' prompt hook did not receive editor metadata')
    assert(not snapshot:find('"text":', 1, true) and not snapshot:find('private prompt text', 1, true),
      provider .. ' prompt hook copied prompt or selection text')
  end
  assert(child(first, "return vim.api.nvim_get_mode().mode") == 'v', 'context query left Visual mode')
  local second_id = vim.fn.sha256(assert(vim.uv.fs_realpath(second))):sub(1, 12)
  assert(context_call(directory, second_id).isError, 'context query read a different workspace socket')
  child(first, [[vim.cmd('normal! ' .. string.char(27))]])
  assert(not vim.json.decode(context_call(directory, id).content[1].text).selection,
    'context query retained a stale selection')
  child(first, ('vim.api.nvim_win_set_buf(0, %d)'):format(original_buf))
  local agent_command_map
  for _, mapping in ipairs(vim.api.nvim_get_keymap('c')) do
    if mapping.lhs == '<CR>' then agent_command_map = mapping.callback; break end
  end
  assert(agent_command_map, 'parent command mapping is missing')
  local previous_type, previous_line = vim.fn.getcmdtype, vim.fn.getcmdline
  vim.fn.getcmdtype = function() return ':' end
  vim.fn.getcmdline = function() return ':lua vim.g.agent_editor_command_visible = true' end
  assert(agent_command_map() == '<C-c>', 'agent-view editor command was not routed')
  vim.fn.getcmdtype, vim.fn.getcmdline = previous_type, previous_line
  assert(vim.wait(3000, function()
    return attached_session() == 'ws-' .. id and child(first, 'return vim.g.agent_editor_command_visible == true')
  end, 25), 'editor command from agent view executed offscreen')
  click_sidebar('Editor', 'main')
  assert(active_window(id) == 'editor', 'editor row did not select the child editor')
  local spare = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'new-window', '-d', '-t', agent_item.name, '-n', 'terminal-holding', '-c', first, 'sleep 30' },
    { text = true }):wait()
  assert(spare.code == 0, spare.stderr)
  local spare_id = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'display-message', '-p', '-t', agent_item.name .. ':terminal-holding', '#{window_id}' },
    { text = true }):wait()
  assert(spare_id.code == 0, spare_id.stderr)
  local terminal_name = 'terminal-' .. vim.trim(spare_id.stdout):sub(2)
  local renamed = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'rename-window', '-t', agent_item.name .. ':terminal-holding', terminal_name },
    { text = true }):wait()
  assert(renamed.code == 0, renamed.stderr)
  vim.cmd.WorkspacePocRefresh()
  assert(vim.wait(3000, function() return sidebar_contains(sidebar_buf, 'Terminal ' .. terminal_name:match('%d+$')) end, 25),
    'surviving terminal did not appear in the sidebar')
  click_sidebar('Terminal ' .. terminal_name:match('%d+$'))
  assert(active_window(id) == terminal_name, 'terminal row did not select the surviving pane')
  local close_map
  for _, mapping in ipairs(vim.api.nvim_get_keymap('c')) do
    if mapping.lhs == '<CR>' then close_map = mapping.callback; break end
  end
  assert(close_map, 'parent child-command mapping is missing')
  local previous_type, previous_line = vim.fn.getcmdtype, vim.fn.getcmdline
  vim.fn.getcmdtype = function() return ':' end
  vim.fn.getcmdline = function() return ':q' end
  assert(close_map() == '<C-c>', '::q was not routed by the parent')
  vim.fn.getcmdtype, vim.fn.getcmdline = previous_type, previous_line
  assert(vim.wait(3000, function()
    local windows = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
      'list-windows', '-t', agent_item.name, '-F', '#{window_name}' }, { text = true }):wait()
    return windows.code == 0 and not windows.stdout:find(terminal_name, 1, true)
  end, 25), '::q did not close the selected terminal view')
  assert(inspect(first).pid == one, '::q on a terminal closed the child editor')
  click_sidebar('Editor', 'main')
  click_sidebar('fake: #' .. first_agent:sub(-4))
  click_sidebar('main')
  assert(active_window(id) == 'editor', 'workspace row did not return to editor')
  click_sidebar('[a] Add')
  assert(vim.api.nvim_get_current_win() == sidebar, 'empty sidebar click did not focus parent')
  local available = agent_manager.available()
  assert(vim.tbl_contains(available, 'codex') and vim.tbl_contains(available, 'claude') and
    vim.tbl_contains(available, 'opencode'), 'provider picker is incomplete')
  vim.cmd.WorkspacePocRefresh()
  local selected = false
  for line, value in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
    if value:find('fake: #', 1, true) then
      vim.api.nvim_win_set_cursor(sidebar, { line, 0 })
      selected = true
      break
    end
  end
  assert(selected, 'agent row is missing from sidebar')
  for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(sidebar_buf, 'n')) do
    if mapping.lhs == 'A' then mapping.callback(); break end
  end
  local picker = _G.workspace_poc_test_picker
  assert(picker and picker.opts.prompt == 'Agent provider:' and
    vim.tbl_contains(picker.choices, 'claude') and vim.tbl_contains(picker.choices, 'codex') and
    vim.tbl_contains(picker.choices, 'opencode'), 'A did not open the Snacks provider picker')
  picker.callback('fake')
  local input = _G.workspace_poc_test_input
  assert(input and input.opts.prompt == 'Agent session name:' and input.opts.default == 'fake-1',
    'Snacks did not prompt for a suggested agent name')
  input.callback('review session')
  local named_id
  assert(vim.wait(2000, function()
    for _, agent in ipairs(agent_manager.list(agent_item)) do
      if agent.name == 'review session' then named_id = agent.id; return true end
    end
    return false
  end, 25), 'named agent did not appear in workspace')
  assert(vim.wait(2000, function()
    for _, line in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
      if line:find('review session', 1, true) then
        assert(vim.trim(line) == '◆ fake: review session', 'named agent row lacks provider prefix')
        return true
      end
    end
    return false
  end, 25), 'named agent row is missing')
  local named_window = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'list-windows', '-t', 'wa-' .. id .. '-' .. named_id, '-F', '#{window_name}' }, { text = true }):wait()
  assert(named_window.stdout:find('agent-review-session', 1, true), 'tmux agent window did not use its name')
  local long_name = 'workspace name longer than the sidebar'
  local long_id = agent_manager.start(agent_item, 'fake', long_name)
  local function long_agent_line()
    for _, line in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
      if line:find('◆ fake: workspace', 1, true) then return line end
    end
  end
  assert(vim.wait(2000, function() return long_agent_line() ~= nil end, 25), 'long agent row is missing')
  local first_long_line = long_agent_line()
  assert(vim.wait(3500, function()
    for _, line in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
      if line:find('◆ fake: ', 1, true) and line ~= first_long_line and
          line:find('◆ fake: #', 1, true) == nil and line:find('review session', 1, true) == nil then
        return true
      end
    end
  end, 50), 'long agent name did not scroll')
  assert(sidebar_status(sidebar_buf, '◆ fake: ', 'WorkspacePocStarting'),
    'scrolling removed the agent status colour')
  local removed_long = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'kill-session', '-t', 'wa-' .. id .. '-' .. long_id },
    { text = true }):wait()
  assert(removed_long.code == 0, removed_long.stderr)
  assert(long_id, 'long agent failed to start')
  assert(not pcall(agent_manager.start, agent_item, 'fake', 'review session'), 'duplicate agent name was accepted')
  local named_state = root .. '/sockets/agents/' .. id .. '--' .. named_id .. '.json'
  local removed = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'kill-session', '-t', 'wa-' .. id .. '-' .. named_id }, { text = true }):wait()
  assert(removed.code == 0, removed.stderr)
  assert(vim.uv.fs_stat(named_state), 'named agent state was unexpectedly deleted')
  assert(vim.wait(4500, function()
    for _, line in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
      if line:find('review session', 1, true) then return false end
    end
    return true
  end, 100), 'closed agent window remained in workspace')
  local reused_id = agent_manager.start(agent_item, 'fake', 'review session')
  assert(reused_id ~= named_id, 'reused agent name inherited an old run ID')
  assert(vim.wait(2000, function()
    local count = 0
    for _, agent in ipairs(agent_manager.list(agent_item)) do
      if agent.name == 'review session' then
        count = count + 1
        assert(agent.id == reused_id, 'stale agent state matched the reused window name')
      end
    end
    return count == 1
  end, 25), 'reused agent name created duplicate sidebar rows')
  assert(not pcall(agent_manager.start, agent_item, 'fake', 'review-session'),
    'agent names that map to the same tmux window were accepted')
  assert(not pcall(agent_manager.start, agent_item, 'fake', 'bad;name'), 'unsafe agent name was accepted')
  removed = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'kill-session', '-t', 'wa-' .. id .. '-' .. reused_id }, { text = true }):wait()
  assert(removed.code == 0, removed.stderr)
  vim.cmd.WorkspacePocRefresh()
  local ghost = root .. '/ghost'
  assert(vim.uv.fs_mkdir(ghost, 448))
  local ghost_id = vim.fn.sha256(assert(vim.uv.fs_realpath(ghost))):sub(1, 12)
  local ghost_session = 'ws-' .. ghost_id
  local created_ghost = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'new-session', '-d', '-s', ghost_session, '-n', 'editor', '-c', ghost, 'sleep 30' }, { text = true }):wait()
  assert(created_ghost.code == 0, created_ghost.stderr)
  local extra_window = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'new-window', '-d', '-t', ghost_session, '-n', 'terminal', '-c', ghost, 'sleep 30' }, { text = true }):wait()
  assert(extra_window.code == 0, extra_window.stderr)
  local metadata = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'set-option', '-t', ghost_session, '@workspace_path', ghost }, { text = true }):wait()
  assert(metadata.code == 0, metadata.stderr)
  vim.cmd.WorkspacePocRefresh()
  local function ghost_editor_visible()
    local lines = vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)
    for index, line in ipairs(lines) do
      if line:find(' ghost', 1, true) then
        return (lines[index + 1] or ''):find('Editor', 1, true) ~= nil
      end
    end
    return nil
  end
  assert(vim.wait(3000, function()
    return ghost_editor_visible() and sidebar_contains(sidebar_buf, '× Editor disconnected')
  end, 25), 'editor with a missing socket did not appear disconnected')
  local closed_editor = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'kill-window', '-t', ghost_session .. ':editor' }, { text = true }):wait()
  assert(closed_editor.code == 0, closed_editor.stderr)
  assert(vim.wait(4500, function() return ghost_editor_visible() == false end, 100),
    'missing editor window remained in workspace')
  local ghost_line
  for index, line in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
    if line:find(' ghost', 1, true) then
      ghost_line = index
      assert(line:find('○ ghost', 1, true), 'workspace with no editor has broken status formatting')
      break
    end
  end
  assert(ghost_line, 'workspace disappeared with its editor')
  vim.cmd.stopinsert()
  vim.api.nvim_set_current_win(sidebar)
  vim.api.nvim_win_set_cursor(sidebar, { ghost_line, 0 })
  local editor_key
  for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(sidebar_buf, 'n')) do
    if mapping.lhs == 'e' then editor_key = mapping.callback; break end
  end
  assert(editor_key, 'editor shortcut is missing')
  editor_key()
  assert(vim.wait(3000, ghost_editor_visible, 25), 'editor shortcut did not recreate the editor window')
  local first_ghost_pid = child(ghost, 'return vim.fn.getpid()')
  closed_editor = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'kill-window', '-t', ghost_session .. ':editor' }, { text = true }):wait()
  assert(closed_editor.code == 0, closed_editor.stderr)
  assert(vim.wait(4500, function() return ghost_editor_visible() == false end, 100),
    'reopened editor row did not disappear after closing')
  click_sidebar(' ghost')
  assert(vim.wait(3000, ghost_editor_visible, 25), 'workspace click did not recreate its editor')
  assert(child(ghost, 'return vim.fn.getpid()') ~= first_ghost_pid,
    'workspace click reused the closed editor process')
  add(first)
  local removed_ghost = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'kill-session', '-t', ghost_session }, { text = true }):wait()
  assert(removed_ghost.code == 0, removed_ghost.stderr)
  local long_path = root .. '/workspace-name-that-is-too-long-for-the-parent-sidebar'
  assert(vim.uv.fs_mkdir(long_path, 448))
  local long_session = 'ws-' .. vim.fn.sha256(assert(vim.uv.fs_realpath(long_path))):sub(1, 12)
  local created_long = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'new-session', '-d', '-s', long_session, '-n', 'terminal', '-c', long_path, 'sleep 30' },
    { text = true }):wait()
  assert(created_long.code == 0, created_long.stderr)
  local long_metadata = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'set-option', '-t', long_session, '@workspace_path', long_path }, { text = true }):wait()
  assert(long_metadata.code == 0, long_metadata.stderr)
  vim.cmd.WorkspacePocRefresh()
  assert(vim.wait(3000, function()
    return sidebar_contains(sidebar_buf, '    ○ workspace-')
  end, 25), 'background workspace discovery did not finish')
  local workspace_scroll_line
  for index, line in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
    if line:find('    ○ workspace-', 1, true) then
      workspace_scroll_line = index
      break
    end
  end
  assert(workspace_scroll_line, 'long workspace row is missing')
  local first_workspace_line = vim.api.nvim_buf_get_lines(sidebar_buf, workspace_scroll_line - 1,
    workspace_scroll_line, false)[1]
  assert(vim.wait(3500, function()
    local line = vim.api.nvim_buf_get_lines(sidebar_buf, workspace_scroll_line - 1,
      workspace_scroll_line, false)[1]
    return line ~= first_workspace_line and line:find('    ○ ', 1, true) and
      vim.fn.strdisplaywidth(line) <= 28
  end, 50), 'long workspace name did not scroll')
  local removed_long_session = vim.system({ 'tmux', '-L', vim.env.NVIM_WORKSPACE_TMUX_SOCKET,
    'kill-session', '-t', long_session }, { text = true }):wait()
  assert(removed_long_session.code == 0, removed_long_session.stderr)
  vim.cmd.WorkspacePocRefresh()
  local state_path = root .. '/sockets/agents/' .. id .. '--' .. first_agent .. '.json'
  assert(vim.wait(2000, function() return vim.uv.fs_stat(state_path) ~= nil end, 25), 'agent state was not written')
  local state = vim.json.decode(table.concat(vim.fn.readfile(state_path), '\n'))
  assert(state.status == 'starting', 'agent did not report startup')
  local script = vim.env.WORKSPACE_POC_TEST_SCRIPT
  local function emit(event, extra)
    local result = vim.system({ vim.fn.exepath('python3'), script, 'hook' }, {
      text = true,
      stdin = vim.json.encode(vim.tbl_extend('force',
        { hook_event_name = event, session_id = 'fake-session' }, extra or {})),
      env = {
        NVIM_WORKSPACE_AGENT_STATE = state_path,
        NVIM_WORKSPACE_AGENT_RUN_ID = state.run_id,
        NVIM_WORKSPACE_AGENT_PROVIDER = 'fake',
      },
    }):wait(3000)
    assert(result.code == 0, result.stderr)
  end
  local fake_label = '◆ fake: #' .. first_agent:sub(-4)
  emit('UserPromptSubmit')
  assert(vim.wait(2000, function() return sidebar_status(sidebar_buf, fake_label, 'WorkspacePocWorking') end, 50),
    'parent missed working event')
  emit('PermissionRequest')
  assert(vim.wait(2000, function() return sidebar_status(sidebar_buf, fake_label, 'WorkspacePocAttention') end, 50),
    'parent missed permission event')
  manager.toggle_sidebar()
  assert(vim.wait(1000, function() return sidebar_contains(sidebar_buf, '›!') end, 50), 'rail missed attention event')
  manager.toggle_sidebar()
  emit('PostToolUse')
  assert(vim.wait(2000, function() return sidebar_status(sidebar_buf, fake_label, 'WorkspacePocWorking') end, 50),
    'parent missed resumed work')
  emit('SubagentStart', { agent_id = 'sub-abc123', agent_type = 'Explore' })
  assert(vim.wait(2000, function() return sidebar_status(sidebar_buf, '◆ Explore #c123', 'WorkspacePocWorking') end, 50),
    'parent missed spawned subagent')
  emit('SubagentStart', { agent_id = 'sub-nested', agent_type = 'Review', parent_agent_id = 'sub-abc123' })
  assert(vim.wait(2000, function() return sidebar_status(sidebar_buf, '◆ Review #sted', 'WorkspacePocWorking') end, 50),
    'parent missed nested subagent')
  emit('SubagentStop', { agent_id = 'sub-nested', agent_type = 'Review', parent_agent_id = 'sub-abc123' })
  emit('SubagentStop', { agent_id = 'sub-abc123', agent_type = 'Explore' })
  assert(vim.wait(2000, function() return sidebar_status(sidebar_buf, '◆ Explore #c123', 'WorkspacePocFinished') end, 50),
    'parent missed finished subagent')
  click_sidebar('main', 'other project')
  local session_before_view = attached_session()
  local agent_window_before_view = active_window(id)
  click_sidebar('◆ Review #sted')
  local view = vim.api.nvim_get_current_win()
  local view_buf = vim.api.nvim_win_get_buf(view)
  assert(view ~= sidebar and view ~= viewport and vim.bo[view_buf].buftype == 'nofile',
    'subagent click did not open its session view')
  assert(vim.bo[view_buf].readonly and not vim.bo[view_buf].modifiable and not vim.bo[view_buf].swapfile,
    'subagent session view accepts edits or has a swap file')
  assert(sidebar_contains(view_buf, 'sub-nested'), 'subagent view did not identify the selected nested agent')
  assert(attached_session() == session_before_view and active_window(id) == agent_window_before_view,
    'subagent click changed the attached session or selected an agent terminal')
  vim.api.nvim_win_close(view, true)
  emit('Stop')
  assert(vim.wait(2000, function() return sidebar_status(sidebar_buf, fake_label, 'WorkspacePocFinished') end, 50),
    'parent missed done event')
  for _, line in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
    assert(vim.fn.strdisplaywidth(line) <= 28, 'sidebar row exceeds its width: ' .. line)
  end
  assert(#vim.api.nvim_buf_get_extmarks(sidebar_buf, -1, 0, -1, {}) > 0,
    'sidebar highlight markers are missing')
  agent_manager.editor(agent_item)
  local child_job = child(first, [[
    local python = vim.fn.exepath('python3')
    local base = assert(vim.env.WORKSPACE_POC_TEST_ROOT)
    local id = vim.fn.sha256(assert(vim.uv.fs_realpath(vim.fn.getcwd()))):sub(1, 12)
    return vim.fn.jobstart({ python, assert(vim.env.WORKSPACE_POC_TEST_SCRIPT), 'run', '--',
      python, '-c', 'import time; time.sleep(8)' }, { env = {
      NVIM_WORKSPACE_AGENT_STATE = base .. '/sockets/agents/' .. id .. '--codex.json',
      NVIM_WORKSPACE_AGENT_RUN_ID = 'child-test-run',
      NVIM_WORKSPACE_AGENT_PROVIDER = 'codex',
      NVIM_WORKSPACE_AGENT_ORIGIN = 'child',
    } })
  ]])
  assert(child_job > 0, 'child agent runner failed to start')
  assert(vim.wait(2000, function() return sidebar_status(sidebar_buf, '◆ codex: #odex', 'WorkspacePocStarting') end, 50),
    'parent missed agent running inside child')
  local codex_launch = child(first, [[
    vim.opt.rtp:prepend(assert(vim.env.WORKSPACE_POC_TEST_CONFIG))
    vim.api.nvim_set_current_dir(vim.env.WORKSPACE_POC_TEST_ROOT)
    package.loaded['snacks.terminal'] = {
      get = function() return nil end,
      open = function(command, opts)
        vim.g.test_codex_command = command
        vim.g.test_codex_env = opts.env
        vim.g.test_codex_cwd = opts.cwd
        return {}
      end,
    }
    require('integrations.codex').setup()
    require('integrations.codex').focus()
    vim.api.nvim_set_current_dir(vim.env.NVIM_WORKSPACE_PATH)
    assert(vim.g.test_codex_command[3] == 'run', 'child Codex did not use status recorder')
    assert(vim.g.test_codex_env.NVIM_WORKSPACE_AGENT_ORIGIN == 'child', 'child status origin is missing')
    package.loaded['integrations.codex'] = { focus = function() vim.g.test_agent_focused = true end }
    return { command = vim.g.test_codex_command, env = vim.g.test_codex_env, cwd = vim.g.test_codex_cwd }
  ]])
  local codex_editor_command = vim.json.decode(codex_launch.env.NVIM_WORKSPACE_EDITOR_COMMAND)
  assert(codex_launch.cwd == directory and vim.deep_equal(codex_editor_command, editor_command(directory, id)),
    'child Codex did not address its workspace after changing directories')
  for _, setting in ipairs {
    'command=' .. vim.json.encode(codex_editor_command[1]),
    'args=' .. vim.json.encode(vim.list_slice(codex_editor_command, 2)),
  } do
    assert(vim.tbl_contains(codex_launch.command, 'mcp_servers.workspace_editor.' .. setting),
      'child Codex did not configure workspace_editor MCP')
  end
  local terminal_fixture = child(first, [[
    local origin = vim.api.nvim_get_current_win()
    vim.cmd('new older.txt')
    vim.cmd('new recent.txt')
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'old', 'unsaved text here' })
    vim.api.nvim_win_set_cursor(0, { 2, 8 })
    vim.cmd('normal! v3l')
    vim.cmd('normal! ' .. string.char(27))
    vim.cmd('new')
    vim.cmd('botright new')
    assert(vim.fn.jobstart({ 'sh', '-c', 'sleep 15' }, { term = true }) > 0)
    return { origin = origin, terminal = vim.api.nvim_get_current_buf() }
  ]])
  local terminal_context = context_request(codex_editor_command)
  assert(not terminal_context.isError, terminal_context.content[1].text)
  local last_file = vim.json.decode(terminal_context.content[1].text)
  assert(last_file.file == directory .. '/recent.txt' and last_file.line == 2 and last_file.column == 12
    and last_file.modified and last_file.selection_active == false and not last_file.selection,
    'child Codex did not receive the most recent file cursor without a stale selection')
  local prompt_result = vim.system({ 'python3', vim.env.WORKSPACE_POC_TEST_SCRIPT, 'hook' }, {
    text = true,
    stdin = vim.json.encode { hook_event_name = 'UserPromptSubmit', prompt = 'private child prompt' },
    env = vim.tbl_extend('force', codex_launch.env, {
      NVIM_WORKSPACE_AGENT_STATE = root .. '/child-editor-context-state.json',
    }),
  }):wait(3500)
  assert(prompt_result.code == 0, prompt_result.stderr)
  local child_snapshot = vim.json.decode(prompt_result.stdout).hookSpecificOutput.additionalContext
  assert(child_snapshot:find('recent.txt', 1, true) and child_snapshot:find('"selection_active":false', 1, true),
    'child Codex prompt hook did not receive editor metadata from terminal focus')
  assert(child(first, 'return vim.api.nvim_get_current_buf()') == terminal_fixture.terminal,
    'editor context changed the focused terminal')
  child(first, ('vim.api.nvim_set_current_win(%d); vim.cmd("only!")'):format(terminal_fixture.origin))
  agent_manager.attach(agent_item, 'codex')
  assert(vim.wait(2000, function()
    return child(first, 'return vim.g.test_agent_focused == true')
  end, 50), 'agent row did not focus child-side terminal')
  add(other)
  local command_map
  for _, mapping in ipairs(vim.api.nvim_get_keymap('c')) do
    if mapping.lhs == '<CR>' then command_map = mapping.callback; break end
  end
  assert(command_map, 'child command-line routing is missing')
  local original_type, original_line = vim.fn.getcmdtype, vim.fn.getcmdline
  vim.fn.getcmdtype = function() return ':' end
  vim.fn.getcmdline = function() return 'lua vim.g.workspace_poc_forwarded = true' end
  assert(command_map() == '<CR>', 'ordinary parent command was intercepted')
  vim.fn.getcmdline = function() return [[:lua vim.g.workspace_poc_forwarded = "child's command"]] end
  assert(command_map() == '<C-c>', '::command did not route to the child')
  vim.fn.getcmdtype = function() return '/' end
  assert(command_map() == '<CR>', 'search command line was intercepted')
  vim.fn.getcmdtype, vim.fn.getcmdline = original_type, original_line
  assert(vim.wait(2000, function()
    return child(other, [[return vim.g.workspace_poc_forwarded == "child's command"]])
  end, 50), '::command did not execute in the active child')
  assert(child(first, 'return vim.g.workspace_poc_forwarded == nil') and
    vim.g.workspace_poc_forwarded == nil, '::command leaked into another editor')
  local other_pid = inspect(other).pid
  assert(vim.uv.kill(other_pid, 'sigstop') == 0, 'could not pause the active child')
  local notify = vim.notify
  local query_timed_out = false
  vim.notify = function(message, ...)
    if message == 'Child RPC timed out' then query_timed_out = true end
    return notify(message, ...)
  end
  local paused_ok, paused_err = xpcall(function()
    local ui_ran = false
    vim.defer_fn(function() ui_ran = true end, 30)
    vim.cmd.WorkspacePocRefresh()
    vim.cmd.WorkspacePocStatus()
    assert(vim.wait(500, function() return ui_ran end, 10) and not query_timed_out,
      'the parent event loop stalled during the child status request')
    assert(vim.wait(3000, function() return query_timed_out end, 25), 'child status request did not time out')
    assert(vim.wait(5000, function() return sidebar_contains(sidebar_buf, '× Editor disconnected') end, 50),
      'sidebar did not mark the paused editor disconnected')
  end, debug.traceback)
  vim.notify = notify
  assert(vim.uv.kill(other_pid, 'sigcont') == 0, 'could not resume the active child')
  assert(paused_ok, paused_err)
  assert(vim.wait(5000, function() return not sidebar_contains(sidebar_buf, '× Editor disconnected') end, 50),
    'sidebar did not recover after the active child resumed')
  assert(inspect(other).pid == other_pid, 'health checks restarted the child')
  local status_message
  vim.notify = function(message, ...)
    if message:find('pid = ' .. other_pid, 1, true) then status_message = message end
    return notify(message, ...)
  end
  vim.cmd.WorkspacePocStatus()
  local status_received = vim.wait(3000, function() return status_message ~= nil end, 25)
  vim.notify = notify
  assert(status_received, 'status query did not recover after the active child resumed')
  local first_socket = root .. '/sockets/' .. id .. '.sock'
  local other_socket = root .. '/sockets/' .. other_id .. '.sock'
  local parked_socket = other_socket .. '.parked'
  assert(vim.uv.fs_rename(other_socket, parked_socket))
  local mismatches = 0
  vim.notify = function(message, ...)
    if message == 'Child RPC socket belongs to a different editor' then
      mismatches = mismatches + 1
      return
    end
    return notify(message, ...)
  end
  local mismap_ok, mismap_error = xpcall(function()
    assert(vim.uv.fs_symlink(first_socket, other_socket))
    vim.cmd.WorkspacePocStatus()
    vim.fn.getcmdtype = function() return ':' end
    vim.fn.getcmdline = function() return ':lua vim.g.workspace_poc_wrong_editor = true' end
    assert(command_map() == '<C-c>', 'mismapped child command was not routed')
    vim.fn.getcmdtype, vim.fn.getcmdline = original_type, original_line
    assert(vim.wait(3000, function() return mismatches == 2 end, 25),
      'status or command accepted a socket from a different workspace')
    assert(child(first, 'return vim.g.workspace_poc_wrong_editor == nil'), 'command reached the wrong editor')
  end, debug.traceback)
  vim.notify = notify
  vim.fn.getcmdtype, vim.fn.getcmdline = original_type, original_line
  if vim.uv.fs_lstat(other_socket) then assert(vim.uv.fs_unlink(other_socket)) end
  assert(vim.uv.fs_rename(parked_socket, other_socket))
  assert(mismap_ok, mismap_error)
  local terminal_colon, literal_colon
  for _, mapping in ipairs(vim.api.nvim_buf_get_keymap(vim.api.nvim_win_get_buf(viewport), 't')) do
    if mapping.lhs == ':' then terminal_colon = mapping.callback end
    if mapping.lhs == '<C-G>:' then literal_colon = mapping.rhs end
  end
  assert(terminal_colon and literal_colon == ':', 'terminal colon mappings are missing')
  terminal_colon()
  assert(vim.api.nvim_get_current_win() == sidebar, 'terminal colon did not focus parent')
  print('create/switch/RPC/unsaved buffer: ok')
else
  local sidebar
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)) == 'workspace-poc://sidebar' then
      sidebar = vim.api.nvim_win_get_buf(win)
    end
  end
  assert(sidebar, 'reopened parent lost sidebar')
  assert(vim.wait(3000, function() return sidebar_status(sidebar, '◆ fake: #', 'WorkspacePocFinished') end, 25),
    'reopened parent lost agent status')
  assert(sidebar_status(sidebar, '◆ Explore #c123', 'WorkspacePocFinished'),
    'reopened parent lost subagent')
  assert(sidebar_status(sidebar, '◆ Review #sted', 'WorkspacePocFinished'),
    'reopened parent lost nested subagent')
  assert(sidebar_status(sidebar, '◆ codex: #odex', 'WorkspacePocStarting'),
    'reopened parent lost child agent status')
  local one = inspect(first)
  local two = inspect(second)
  local three = inspect(root .. '/three')
  local four = inspect(root .. '/four')
  assert(inspect(other).pid ~= one.pid, 'independent project stopped with parent')
  assert(one.modified and one.line == 'unsaved work survives', 'child stopped with parent')
  assert(one.pid ~= two.pid and one.pid ~= three.pid and one.pid ~= four.pid,
    'children share a process after reattach')
  add(first)
  print('parent restart/reattach: ok')
end
