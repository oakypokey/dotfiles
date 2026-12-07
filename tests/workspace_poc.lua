local root = assert(vim.env.WORKSPACE_POC_TEST_ROOT)
local stage = assert(vim.env.WORKSPACE_POC_TEST_STAGE)
local first = root .. '/one space'
local second = root .. '/two'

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
    modified = vim.bo.modified, line = vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] }]])
end

if stage == 'create' then
  local manager = require('workspace_poc')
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
  local one = child(first, [[
    vim.cmd.enew()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'unsaved work survives' })
    return vim.fn.getpid()
  ]])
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
  local sidebar_lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(sidebar), 0, -1, false)
  local project_count = 0
  local main_count = 0
  local feature_count = 0
  for _, line in ipairs(sidebar_lines) do
    if line:find('one space', 1, true) then project_count = project_count + 1 end
    if line:find('main', 1, true) then main_count = main_count + 1 end
    if line:find('feature-two', 1, true) then feature_count = feature_count + 1 end
  end
  assert(project_count == 1 and main_count == 1 and feature_count == 1,
    'Git worktrees are not grouped under one project')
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
  print('create/switch/RPC/unsaved buffer: ok')
else
  local one = inspect(first)
  local two = inspect(second)
  local three = inspect(root .. '/three')
  local four = inspect(root .. '/four')
  assert(one.modified and one.line == 'unsaved work survives', 'child stopped with parent')
  assert(one.pid ~= two.pid and one.pid ~= three.pid and one.pid ~= four.pid,
    'children share a process after reattach')
  add(first)
  print('parent restart/reattach: ok')
end
