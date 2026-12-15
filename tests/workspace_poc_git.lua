local git = require('workspace_poc.git')
local uv = vim.uv
local root_tmp = vim.env.WORKSPACE_POC_TEST_ROOT or vim.env.TMPDIR or '/tmp'
local base = assert(uv.fs_realpath(root_tmp)) .. '/workspace-poc-git-' .. uv.hrtime()
assert(uv.fs_mkdir(base, 448))
local root, linked = base .. '/main repo', base .. '/linked worktree'
assert(uv.fs_mkdir(root, 448))

local function command(args)
  local result = vim.system(args, { text = true }):wait()
  assert(result.code == 0, result.stderr)
  return result
end

local function g(path, ...)
  return command({ 'git', '-C', path, ... })
end

local function async(fn)
  local value, err, done
  fn(function(v, e) value, err, done = v, e, true end)
  assert(vim.wait(5000, function() return done end, 10), 'Git callback timed out')
  assert(value, err)
  return value
end

command({ 'git', 'init', '-q', '-b', 'main', root })
g(root, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '--allow-empty', '-m', 'seed', '-q')
g(root, 'worktree', 'add', '-q', '-b', 'topic', linked)

local trees = async(function(cb) git.list_worktrees(root, cb) end)
assert(#trees == 2 and trees[1].primary and not trees[2].primary)
assert(trees[1].path == root and trees[2].path == linked and trees[2].branch == 'topic', vim.inspect(trees))
local sync_trees = assert(git.list_worktrees(root))
assert(#sync_trees == 2)
g(root, 'worktree', 'lock', '--reason', 'test lock', linked)
assert(git.list_worktrees(root)[2].locked == 'test lock')
g(root, 'worktree', 'unlock', linked)

local rename_new, rename_old = ' new\r\nname ', ' old\nname '
local parsed = git._parse_status('2 R. N... 100644 100644 100644 abc def R100 ' .. rename_new .. '\0' .. rename_old .. '\0')
assert(parsed.total == 1 and parsed.files[1].path == rename_new and parsed.files[1].original_path == rename_old)

local tracked, untracked = 'tracked file.txt', 'untracked file.txt'
local fd = assert(uv.fs_open(linked .. '/' .. tracked, 'w', 420)); assert(uv.fs_write(fd, 'base\n', -1)); uv.fs_close(fd)
g(linked, 'add', '--', tracked)
g(linked, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-m', 'tracked', '-q')
g(linked, 'branch', 'unmerged')
assert(not git.delete_branch(root, 'unmerged'), 'deleted unmerged branch')
fd = assert(uv.fs_open(linked .. '/.gitignore', 'w', 420)); assert(uv.fs_write(fd, 'ignored*\n', -1)); uv.fs_close(fd)
g(linked, 'add', '--', '.gitignore')
g(linked, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-m', 'ignore rule', '-q')
g(root, 'merge', '--ff-only', 'topic', '-q')
fd = assert(uv.fs_open(linked .. '/' .. tracked, 'w', 420)); assert(uv.fs_write(fd, 'changed\n', -1)); uv.fs_close(fd)
fd = assert(uv.fs_open(linked .. '/' .. untracked, 'w', 420)); assert(uv.fs_write(fd, 'new\n', -1)); uv.fs_close(fd)
local staged = 'staged file.txt'
fd = assert(uv.fs_open(linked .. '/' .. staged, 'w', 420)); assert(uv.fs_write(fd, 'staged\n', -1)); uv.fs_close(fd)
g(linked, 'add', '--', staged)
fd = assert(uv.fs_open(linked .. '/ignored artifact', 'w', 420)); assert(uv.fs_write(fd, 'ignored\n', -1)); uv.fs_close(fd)

local old_git_dir, old_config_count = vim.env.GIT_DIR, vim.env.GIT_CONFIG_COUNT
local old_config_key, old_config_value = vim.env.GIT_CONFIG_KEY_0, vim.env.GIT_CONFIG_VALUE_0
vim.env.GIT_DIR = root .. '/.git'
vim.env.GIT_CONFIG_COUNT, vim.env.GIT_CONFIG_KEY_0, vim.env.GIT_CONFIG_VALUE_0 = '1', 'core.bare', 'true'
local repo_identity = assert(git.repository_identity(linked))
local topic_identity = assert(git.branch_identity(linked, 'topic'))
assert(repo_identity.path == topic_identity.path and repo_identity.dev == topic_identity.dev and repo_identity.ino == topic_identity.ino)
assert(topic_identity.git_dir:find('/worktrees/', 1, true) and topic_identity.oid)
vim.env.GIT_DIR, vim.env.GIT_CONFIG_COUNT = old_git_dir, old_config_count
vim.env.GIT_CONFIG_KEY_0, vim.env.GIT_CONFIG_VALUE_0 = old_config_key, old_config_value

-- Repository-defined fsmonitor helpers run as child processes and can hold the
-- output pipes open after Git times out. Status and review must bypass them.
local fsmonitor = base .. '/fsmonitor-helper'
local fsmonitor_marker = fsmonitor .. '.called'
assert(vim.fn.writefile({ '#!/bin/sh', 'touch ' .. vim.fn.shellescape(fsmonitor_marker), 'exit 1' }, fsmonitor) == 0)
assert(uv.fs_chmod(fsmonitor, 493))
g(root, 'config', 'core.fsmonitor', fsmonitor)
g(linked, 'status', '--porcelain')
assert(uv.fs_unlink(fsmonitor_marker), 'control status did not invoke the configured fsmonitor helper')

local state = async(function(cb) git.status(linked, cb) end)
assert(state.total == 3 and state.untracked == 1 and state.staged == 1 and state.unstaged == 1, vim.inspect(state))
local saw_tracked, saw_staged, saw_untracked = false, false, false
for _, file in ipairs(state.files) do
  if file.path == tracked and file.status == '.M' then saw_tracked = true end
  if file.path == staged and file.status == 'A.' then saw_staged = true end
  if file.path == untracked and file.untracked then saw_untracked = true end
end
assert(saw_tracked and saw_staged and saw_untracked, vim.inspect(state))
local sync_state = assert(git.status(linked))
assert(sync_state.total == state.total)

local report = async(function(cb) git.review(linked, cb) end)
assert(report.root == linked and #report.status.files == 3)
assert(report.staged_diff:find('staged', 1, true) and report.unstaged_diff:find('changed', 1, true))
local untracked_in_report = false
for _, file in ipairs(report.status.files) do if file.path == untracked and file.untracked then untracked_in_report = true end end
assert(untracked_in_report)
assert(not uv.fs_stat(fsmonitor_marker), 'workspace status or review invoked the configured fsmonitor helper')
g(root, 'config', '--unset', 'core.fsmonitor')

-- A child that still owns Git's output pipes can withhold its completion
-- callback even after Git has been killed. Release the waiting status anyway.
local original_system = vim.system
local complete_git, killed, callbacks, timeout_error
vim.system = function(_, _, on_exit)
  complete_git = on_exit
  return { kill = function(_, signal) killed = signal end }
end
callbacks = 0
git.status(linked, function(value, err)
  assert(not value)
  callbacks = callbacks + 1
  timeout_error = err
end)
vim.system = original_system
assert(vim.wait(6000, function() return callbacks > 0 end, 10), 'background status did not meet its deadline')
assert(killed == 9 and timeout_error == 'Git command timed out', 'background status did not report the timeout')
complete_git({ code = 1 })
assert(not vim.wait(50, function() return callbacks > 1 end, 10), 'late Git completion called the status callback again')

local removed, remove_err = git.archive_worktree(root, root)
assert(not removed and remove_err:find('primary', 1, true))
removed, remove_err = git.archive_worktree(root, linked)
assert(not removed and remove_err, 'dirty worktree removal should be refused')
local deleted, delete_err = git.delete_branch(root, '@{-1}')
assert(not deleted and delete_err)
g(linked, 'reset', '-q', 'HEAD', '--', staged)
g(linked, 'checkout', '--', tracked)
assert(uv.fs_unlink(linked .. '/' .. untracked))
assert(uv.fs_unlink(linked .. '/' .. staged))
removed, remove_err = git.archive_worktree(root, linked)
assert(not removed and remove_err:find('ignored', 1, true), 'ignored file did not block worktree removal')
assert(uv.fs_unlink(linked .. '/ignored artifact'))
g(linked, 'update-index', '--assume-unchanged', '--', tracked)
fd = assert(uv.fs_open(linked .. '/' .. tracked, 'w', 420)); assert(uv.fs_write(fd, 'hidden assume change\n', -1)); uv.fs_close(fd)
assert(git.status(linked).total == 0, 'assume-unchanged change was visible to status')
removed, remove_err = git.archive_worktree(root, linked)
assert(not removed and remove_err:find('assume-unchanged', 1, true), 'assume-unchanged entry did not block removal')
fd = assert(uv.fs_open(linked .. '/' .. tracked, 'r', 420)); local assume_contents = uv.fs_read(fd, 100, 0); uv.fs_close(fd)
assert(assume_contents == 'hidden assume change\n', 'removal lost assume-unchanged contents')
g(linked, 'update-index', '--no-assume-unchanged', '--', tracked)
g(linked, 'checkout', '--', tracked)
g(linked, 'update-index', '--skip-worktree', '--', tracked)
fd = assert(uv.fs_open(linked .. '/' .. tracked, 'w', 420)); assert(uv.fs_write(fd, 'hidden skip change\n', -1)); uv.fs_close(fd)
assert(git.status(linked).total == 0, 'skip-worktree change was visible to status')
removed, remove_err = git.archive_worktree(root, linked)
assert(not removed and remove_err:find('skip-worktree', 1, true), 'skip-worktree entry did not block removal')
fd = assert(uv.fs_open(linked .. '/' .. tracked, 'r', 420)); local skip_contents = uv.fs_read(fd, 100, 0); uv.fs_close(fd)
assert(skip_contents == 'hidden skip change\n', 'removal lost skip-worktree contents')
g(linked, 'update-index', '--no-skip-worktree', '--', tracked)
g(linked, 'checkout', '--', tracked)
g(linked, 'checkout', '--detach', '-q')
local detached_head = vim.trim(g(linked, 'rev-parse', 'HEAD').stdout)
g(linked, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '--allow-empty', '-m', 'detached data', '-q')
local detached_new_head = vim.trim(g(linked, 'rev-parse', 'HEAD').stdout)
removed, remove_err = git.archive_worktree(root, linked)
assert(not removed and remove_err:find('detached', 1, true), 'detached worktree removal was accepted')
assert(uv.fs_stat(linked) and vim.trim(g(linked, 'rev-parse', 'HEAD').stdout) == detached_new_head
  and detached_new_head ~= detached_head, 'detached worktree contents changed after refused removal')
g(linked, 'checkout', 'topic', '-q')
local alternate = base .. '/alternate repo'
command({ 'git', 'clone', '-q', root, alternate })
g(alternate, 'branch', 'topic', 'origin/topic')
local other_identity = assert(git.branch_identity(alternate, 'topic'))
deleted, delete_err = git.delete_branch(root, 'topic', other_identity)
assert(not deleted and delete_err:find('changed', 1, true), 'branch identity from a different repository was accepted')
local expected_identity = assert(git.branch_identity(root, 'topic'))
g(root, 'config', 'branch.topic.description', 'remove after safe deletion')
local linked_stat = assert(uv.fs_stat(linked))
local native_system, native_rename = vim.system, uv.fs_rename
local injected = false
local late_commit, late_blob
uv.fs_rename = function(source, destination)
  if not injected and source == linked and destination:find('/.workspace-poc-kept-', 1, true) then
    injected = true
    local list = native_system({ 'git', '-C', root, 'worktree', 'list', '--porcelain' }, { text = true }):wait()
    assert(list.code == 0 and list.stdout:find('worktree ' .. linked, 1, true)
      and list.stdout:find('locked Archived by workspace manager', 1, true),
      'worktree was not locked before the filesystem move')
    local absent, _, code = uv.fs_lstat(destination)
    assert(not absent and code == 'ENOENT', 'archive destination was not absent before the move')
    g(linked, 'checkout', '--detach', '-q')
    g(linked, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
      'commit', '--allow-empty', '-m', 'late detached commit', '-q')
    late_commit = vim.trim(g(linked, 'rev-parse', 'HEAD').stdout)
    local late = assert(uv.fs_open(linked .. '/late staged blob', 'w', 420))
    assert(uv.fs_write(late, 'created and staged after clean preflight\n', -1))
    assert(uv.fs_close(late))
    g(linked, 'add', '--', 'late staged blob')
    late_blob = vim.trim(g(linked, 'rev-parse', ':late staged blob').stdout)
    assert(uv.fs_unlink(linked .. '/late staged blob'))
    local changed = assert(uv.fs_open(linked .. '/late staged blob', 'w', 420))
    assert(uv.fs_write(changed, 'different late disk bytes\n', -1))
    assert(uv.fs_close(changed))
  end
  local renamed, rename_err = native_rename(source, destination)
  if renamed and injected then g(root, 'worktree', 'prune', '--expire=now') end
  return renamed, rename_err
end
local safely_archived, kept_path = git.archive_worktree(root, linked)
uv.fs_rename = native_rename
assert(injected, 'late commit and staged blob were not injected at the move boundary')
assert(safely_archived and kept_path, 'clean worktree was not safely archived: ' .. tostring(kept_path))
local kept_stat = assert(uv.fs_stat(kept_path))
assert(kept_stat.dev == linked_stat.dev and kept_stat.ino == linked_stat.ino, 'kept archive is not the original worktree directory')
fd = assert(uv.fs_open(kept_path .. '/late staged blob', 'r', 420))
local late_contents = uv.fs_read(fd, 200, 0)
assert(uv.fs_close(fd))
assert(late_contents == 'different late disk bytes\n', 'late disk contents were lost during archiving')
local archived_trees = assert(git.list_worktrees(root))
local locked_source = vim.iter(archived_trees):find(function(item) return item.path == linked end)
assert(locked_source and locked_source.locked, 'original worktree registration was removed or left unlocked')
assert(not vim.iter(archived_trees):any(function(item) return item.path == kept_path end),
  'archive automatically rewrote the Git registration')
g(root, 'worktree', 'repair', '--', kept_path)
local repaired_archive = vim.iter(assert(git.list_worktrees(root))):find(function(item) return item.path == kept_path end)
assert(repaired_archive and repaired_archive.locked, 'manual repair did not recover the locked archive registration')
assert(vim.trim(g(kept_path, 'rev-parse', 'HEAD').stdout) == late_commit, 'late detached HEAD was not retained')
assert(vim.trim(g(kept_path, 'rev-parse', ':late staged blob').stdout) == late_blob, 'late staged index entry was not retained')
g(root, 'reflog', 'expire', '--expire=now', '--expire-unreachable=now', '--all')
g(root, 'gc', '--prune=now')
assert(g(kept_path, 'cat-file', '-e', late_commit).code == 0, 'git gc pruned late detached commit from archived HEAD')
assert(g(kept_path, 'cat-file', '-e', late_blob).code == 0, 'git gc pruned late staged blob from archived index')
local staged_contents = g(kept_path, 'cat-file', '-p', late_blob)
assert(staged_contents.code == 0 and staged_contents.stdout == 'created and staged after clean preflight\n',
  'git gc or archive changed staged blob contents')
assert(git.delete_branch(root, 'topic', expected_identity))
local branch_config = vim.system({ 'git', '-C', root, 'config', '--get-regexp', '^branch\\.topic\\.' },
  { text = true }):wait()
assert(branch_config.code ~= 0,
  'native branch deletion left branch configuration behind')
assert(#git.list_worktrees(root) == 2, 'archived checkout registration was not retained')

local real_rename = uv.fs_rename

-- A replacement repository can contain the same worktree admin directory name.
-- The archive must retain its original checkout without redirecting that entry.
local original_root = base .. '/archive repository'
local displaced_root = base .. '/displaced archive repository'
local replacement_root = base .. '/replacement archive repository'
local original_link = base .. '/original/linked'
local replacement_link = base .. '/replacement/linked'
for _, fixture in ipairs({ { original_root, original_link }, { replacement_root, replacement_link } }) do
  local repo, checkout = unpack(fixture)
  command({ 'git', 'init', '-q', '-b', 'main', repo })
  g(repo, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
    'commit', '--allow-empty', '-m', repo, '-q')
  g(repo, 'worktree', 'add', '-q', '-b', 'topic', checkout)
end
g(replacement_root, 'worktree', 'lock', '--reason', 'replacement lock', replacement_link)
local replacement_admin = '/.git/worktrees/linked/gitdir'
local replacement_registration = vim.fn.readfile(replacement_root .. replacement_admin)
local original_link_stat = assert(uv.fs_stat(original_link))
local swapped_archive
uv.fs_rename = function(source, destination)
  local moved, err = real_rename(source, destination)
  if moved and source == original_link then
    swapped_archive = destination
    assert(real_rename(original_root, displaced_root))
    assert(real_rename(replacement_root, original_root))
  end
  return moved, err
end
local swap_ok, swap_result = git.archive_worktree(original_root, original_link)
uv.fs_rename = real_rename
assert(swapped_archive and swap_ok and swap_result == swapped_archive,
  'archive did not report the preserved checkout: ' .. tostring(swap_result))
local swapped_stat = assert(uv.fs_stat(swapped_archive))
assert(swapped_stat.dev == original_link_stat.dev and swapped_stat.ino == original_link_stat.ino,
  'repository replacement changed the archived checkout')
assert(vim.deep_equal(vim.fn.readfile(original_root .. replacement_admin), replacement_registration),
  'archive rewrote the replacement repository registration')
local original_after_swap = assert(git.list_worktrees(displaced_root))[2]
assert(original_after_swap.path == original_link and original_after_swap.locked,
  'archive lost the original locked registration')

-- Advance a merged tip immediately before native branch -d. The prepared hook
-- must reject deletion and still chain the repository's existing hook.
g(root, 'branch', 'race-topic')
local race_identity = assert(git.branch_identity(root, 'race-topic'))
local hooks = base .. '/existing-hooks'
assert(uv.fs_mkdir(hooks, 448))
local hook_log = base .. '/existing-hook.log'
g(root, 'config', 'core.hooksPath', '../existing-hooks')
local existing_hook = table.concat({
  '#!/bin/sh',
  'printf "%s\\n" "$1" >> ' .. string.format('%q', hook_log),
  'cat >> ' .. string.format('%q', hook_log),
  'printf "\\n" >> ' .. string.format('%q', hook_log),
  '',
}, '\n')
local hook_file = hooks .. '/reference-transaction'
local fd_hook = assert(uv.fs_open(hook_file, 'w', 493))
assert(uv.fs_write(fd_hook, existing_hook, -1)); uv.fs_close(fd_hook)
local tree = vim.trim(g(root, 'rev-parse', 'HEAD^{tree}').stdout)
local head = vim.trim(g(root, 'rev-parse', 'HEAD').stdout)
local race_oid = vim.trim(command({ 'git', '-C', root, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
  'commit-tree', tree, '-p', head, '-m', 'race tip' }).stdout)
local native_system = vim.system
local injected = false
vim.system = function(args, opts, callback)
  local joined = table.concat(args, '\0')
  if not injected and joined:find('\0branch\0-d\0', 1, true)
      and joined:find('\0race-topic', 1, true) then
    injected = true
    g(root, 'update-ref', 'refs/heads/main', race_oid, head)
    g(root, 'update-ref', 'refs/heads/race-topic', race_oid, race_identity.oid)
    assert(uv.fs_unlink(hook_log))
  end
  return native_system(args, opts, callback)
end
local race_deleted, race_err = git.delete_branch(root, 'race-topic', race_identity)
vim.system = native_system
assert(injected, 'branch tip was not advanced at the native deletion boundary')
assert(not race_deleted and race_err and race_err:find('Repository or branch changed since confirmation', 1, true),
  'native merge check hid a failure in the prepared guard: ' .. tostring(race_err))
assert(vim.trim(g(root, 'rev-parse', 'refs/heads/race-topic').stdout) == race_oid, 'lost the concurrently moved branch tip')
local hook_records = table.concat(vim.fn.readfile(hook_log), '\n')
assert(hook_records:find('prepared', 1, true) and hook_records:find('refs/heads/race-topic', 1, true),
  'prepared guard did not chain the existing reference-transaction hook')

-- Swap the repository path for a same-OID clone at the native invocation.
-- The prepared hook must bind approval to the original common-dir identity.
g(root, 'branch', 'swap-topic')
local swap_identity = assert(git.branch_identity(root, 'swap-topic'))
local same_oid_clone = base .. '/same oid clone'
command({ 'git', 'clone', '-q', '--no-hardlinks', root, same_oid_clone })
g(same_oid_clone, 'branch', 'swap-topic')
assert(vim.trim(g(same_oid_clone, 'rev-parse', 'refs/heads/swap-topic').stdout) == swap_identity.oid)
local moved_root = base .. '/moved original repo'
local swapped = false
vim.system = function(args, opts, callback)
  local joined = table.concat(args, '\0')
  if not swapped and joined:find('\0branch\0-d\0', 1, true)
      and joined:find('\0swap-topic', 1, true) then
    swapped = true
    assert(uv.fs_rename(root, moved_root))
    assert(uv.fs_rename(same_oid_clone, root))
  end
  return native_system(args, opts, callback)
end
local swap_deleted, swap_err = git.delete_branch(root, 'swap-topic', swap_identity)
vim.system = native_system
assert(swapped, 'repository path was not swapped at the native deletion boundary')
assert(not swap_deleted and swap_err and swap_err:find('Repository or branch changed since confirmation', 1, true),
  'native checks hid a failure in the prepared repository identity guard: ' .. tostring(swap_err))
assert(vim.trim(g(root, 'rev-parse', 'refs/heads/swap-topic').stdout) == swap_identity.oid,
  'deleted branch from replacement repository')
assert(vim.trim(g(moved_root, 'rev-parse', 'refs/heads/swap-topic').stdout) == swap_identity.oid,
  'changed the original repository during path swap')

vim.fn.delete(base, 'rf')
print('workspace Git backend: ok')
