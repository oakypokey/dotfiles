local manager = require('workspace_poc')
local root = assert(vim.uv.fs_realpath(vim.env.WORKSPACE_POC_TEST_ROOT))
local primary, linked = root .. '/review repo', root .. '/linked worktree'

local function git(path, ...)
  return vim.system({ 'git', '-C', path, ... }, { text = true }):wait(3000)
end

local function git_ok(path, ...)
  local result = git(path, ...)
  assert(result.code == 0, result.stderr)
end

local function child(path, code)
  local socket = vim.env.NVIM_WORKSPACE_SOCKET_DIR .. '/' .. vim.fn.sha256(path):sub(1, 12) .. '.sock'
  local ch
  assert(vim.wait(3000, function()
    if not vim.uv.fs_stat(socket) then return false end
    local connected, value = pcall(vim.fn.sockconnect, 'pipe', socket, { rpc = true })
    if not connected or value <= 0 then return false end
    ch = value
    return true
  end, 20), 'child did not start: ' .. path)
  local ok, value = pcall(vim.rpcrequest, ch, 'nvim_exec_lua', code, {})
  vim.fn.chanclose(ch)
  assert(ok, value)
  return value
end

local function visible(text)
  local sidebar = vim.fn.bufnr('workspace-poc://sidebar')
  for _, line in ipairs(vim.api.nvim_buf_get_lines(sidebar, 0, -1, false)) do
    if line:find(text, 1, true) then return true end
  end
  return false
end

assert(vim.fn.mkdir(primary) == 1)
git_ok(primary, 'init', '-q', '-b', 'main')
vim.fn.writefile({ 'before-staging' }, primary .. '/stage me')
vim.fn.writefile({ 'before-edit' }, primary .. '/edit me')
git_ok(primary, 'add', '--', 'stage me', 'edit me')
git_ok(primary, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'seed')
git_ok(primary, 'worktree', 'add', '-q', '-b', 'review', linked)
git_ok(primary, 'branch', 'cancelled')

local foreign = root .. '/foreign repo'
assert(vim.fn.mkdir(foreign) == 1)
git_ok(foreign, 'init', '-q', '-b', 'other')
git_ok(foreign, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'seed', '--allow-empty')
local previous_git_dir = vim.env.GIT_DIR
vim.env.GIT_DIR = foreign .. '/.git'
local select = vim.ui.select
vim.ui.select = function(choices, _, callback)
  for index, choice in ipairs(choices) do
    if choice.path == linked then return callback(choice, index) end
  end
  error('existing worktree missing from discovery')
end
manager.discover_worktrees(primary)
assert(vim.wait(4000, function()
  return visible('▾ review repo') and visible('● review')
end, 20), 'discovered worktree was not registered under the selected Git project')
vim.env.GIT_DIR = previous_git_dir
local unsaved = child(linked, [[
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'unsaved review buffer' })
  return vim.api.nvim_get_current_buf()
]])
vim.cmd.WorkspacePocAdd(primary)
assert(child(primary, 'return vim.fn.getcwd()') == primary)
vim.fn.writefile({ 'staged review line' }, linked .. '/stage me')
git_ok(linked, 'add', '--', 'stage me')
vim.fn.writefile({ 'unstaged review line' }, linked .. '/edit me')
vim.fn.writefile({ 'untracked' }, linked .. '/untracked file')
vim.cmd.WorkspacePocRefresh()
assert(vim.wait(8000, function() return visible('*3') end, 20), 'sidebar never rendered Git dirty count')
manager.review_worktree(linked)
assert(vim.wait(4000, function()
  return child(linked, [[return vim.api.nvim_get_current_line():find('Git review for ', 1, true) ~= nil]])
end, 20), 'Git review did not open in the selected child')
local review = table.concat(child(linked, 'return vim.api.nvim_buf_get_lines(0, 0, -1, false)'), '\n')
for _, expected in ipairs({ '+staged review line', '+unstaged review line', 'untracked file' }) do
  assert(review:find(expected, 1, true), 'Git review missing ' .. expected)
end
assert(child(primary, 'return vim.api.nvim_get_current_line()') == '', 'review opened in the previously active child')
assert(child(linked, 'return vim.bo[' .. unsaved .. '].modified'), 'review discarded unsaved state')
assert(child(linked, 'return vim.api.nvim_buf_get_lines(' .. unsaved .. ', 0, -1, false)[1]') == 'unsaved review buffer')
assert(child(linked, [[
  for index, line in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if line == '?? untracked file' then
      vim.api.nvim_win_set_cursor(0, { index, 0 })
      for _, map in ipairs(vim.api.nvim_buf_get_keymap(0, 'n')) do
        if map.lhs == '<CR>' then map.callback() end
      end
      return vim.api.nvim_get_current_line()
    end
  end
]]) == 'untracked', 'the review did not open the selected untracked file')

local confirmation = 2
vim.ui.select = function(choices, _, callback) callback(choices[confirmation], confirmation) end
manager.archive_worktree(linked)
assert(vim.uv.fs_stat(linked), 'removal accepted a live workspace')
manager.delete_branch('review', primary)
assert(git(primary, 'show-ref', '--verify', 'refs/heads/review').code == 0, 'deleted a checked-out branch')
child(linked, 'vim.api.nvim_buf_delete(' .. unsaved .. ', { force = true })')
local function stop(path)
  local done, failure
  manager.stop_workspace(path, function(ok, err) done, failure = ok, err end)
  assert(vim.wait(5000, function() return done ~= nil end, 20) and done, failure)
end
stop(linked)
manager.archive_worktree(linked)
assert(vim.uv.fs_stat(linked), 'removal accepted dirty files')
git_ok(linked, 'restore', '--source=HEAD', '--staged', '--worktree', '--', 'stage me', 'edit me')
manager.archive_worktree(linked)
assert(vim.uv.fs_stat(linked), 'removal accepted untracked files')
assert(vim.uv.fs_unlink(linked .. '/untracked file'))
vim.fn.writefile({ 'ignored data' }, primary .. '/.git/info/exclude', 'a')
vim.fn.writefile({ 'preserve this' }, linked .. '/ignored data')
vim.fn.writefile({ 'count this' }, linked .. '/visible data')
vim.cmd.WorkspacePocRefresh()
assert(vim.wait(8000, function() return visible('*1') end, 20), 'ignored files inflated the sidebar dirty count')
assert(vim.uv.fs_unlink(linked .. '/visible data'))
manager.archive_worktree(linked)
assert(vim.uv.fs_stat(linked .. '/ignored data'), 'removal lost ignored file contents')
assert(vim.uv.fs_unlink(linked .. '/ignored data'))
confirmation = 1
manager.archive_worktree(linked)
manager.delete_branch('cancelled', primary)
assert(vim.uv.fs_stat(linked), 'ignored removal cancellation')
assert(git(primary, 'show-ref', '--verify', 'refs/heads/cancelled').code == 0, 'ignored branch-delete cancellation')

confirmation = 2
local notify, archive = vim.notify
vim.notify = function(message, ...)
  if message:find('git worktree repair', 1, true) then
    archive = message:match('^Worktree moved to archive at (.-)%. Git still records') or archive
  end
  return notify(message, ...)
end
manager.archive_worktree(linked)
vim.notify = notify
assert(not vim.uv.fs_stat(linked), 'confirmed clean worktree archive failed')
assert(archive and vim.fn.readfile(archive .. '/edit me')[1] == 'before-edit',
  'archiving did not report a recoverable checkout')
assert(git(primary, 'show-ref', '--verify', 'refs/heads/review').code == 0, 'archiving deleted the branch')
assert(vim.wait(4000, function() return visible('review [missing]') end, 20), 'archiving also unregistered the workspace')
local archived_list = git(primary, 'worktree', 'list', '--porcelain')
assert(archived_list.code == 0 and archived_list.stdout:find('worktree ' .. linked, 1, true)
  and not archived_list.stdout:find('worktree ' .. archive, 1, true)
  and archived_list.stdout:find('locked', 1, true), 'Git registration was not retained and locked')
manager.delete_branch('review', primary)
assert(git(primary, 'show-ref', '--verify', 'refs/heads/review').code == 0,
  'deleted a branch whose original registration is locked')
git_ok(primary, 'worktree', 'repair', '--', archive)
git_ok(primary, 'worktree', 'unlock', archive)
git_ok(primary, 'worktree', 'remove', '--force', archive)
manager.unregister_workspace(linked)
assert(vim.wait(4000, function() return not visible('review [missing]') end, 20))
git_ok(foreign, 'branch', 'review')
local redirects = {
  GIT_DIR = foreign .. '/.git',
  GIT_WORK_TREE = foreign,
  GIT_INDEX_FILE = foreign .. '/.git/index',
  GIT_NAMESPACE = 'foreign',
}
local saved = {}
for key, value in pairs(redirects) do
  saved[key] = vim.env[key] or false
  vim.env[key] = value
end
manager.delete_branch('review', primary)
for key in pairs(redirects) do vim.env[key] = saved[key] or nil end
assert(git(primary, 'show-ref', '--verify', 'refs/heads/review').code ~= 0, 'merged branch deletion failed')
assert(git(foreign, 'show-ref', '--verify', 'refs/heads/review').code == 0, 'Git environment redirected branch deletion')

git_ok(foreign, 'branch', 'keep-across-tip-change')
vim.ui.select = function(choices, _, callback)
  git_ok(foreign, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'new tip', '--allow-empty')
  git_ok(foreign, 'branch', '-f', 'keep-across-tip-change', 'HEAD')
  callback(choices[2], 2)
end
manager.delete_branch('keep-across-tip-change', foreign)
assert(git(foreign, 'show-ref', '--verify', 'refs/heads/keep-across-tip-change').code == 0, 'deleted a changed branch tip')

local replacement, moved = root .. '/replacement repo', root .. '/moved repo'
git_ok(foreign, 'branch', 'keep-across-swap')
git_ok(root, 'clone', '-q', '--no-hardlinks', foreign, replacement)
git_ok(replacement, 'branch', 'keep-across-swap')
vim.ui.select = function(choices, _, callback)
  assert(vim.uv.fs_rename(foreign, moved))
  assert(vim.uv.fs_rename(replacement, foreign))
  callback(choices[2], 2)
end
manager.delete_branch('keep-across-swap', foreign)
assert(git(foreign, 'show-ref', '--verify', 'refs/heads/keep-across-swap').code == 0, 'deleted branch in replacement repository')
assert(git(moved, 'show-ref', '--verify', 'refs/heads/keep-across-swap').code == 0, 'deleted branch in moved repository')
vim.ui.select = function(choices, _, callback) callback(choices[confirmation], confirmation) end

stop(primary)
manager.archive_worktree(primary)
assert(vim.uv.fs_stat(primary), 'removed the primary worktree')
vim.ui.select = select
print('Git discovery, dirty status, child review, and worktree archiving: ok')
