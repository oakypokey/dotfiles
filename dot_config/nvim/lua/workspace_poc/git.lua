-- Small, read-only Git inspection helpers plus narrowly scoped safe mutations.
-- The child editor supplies its local probe when loading this file over RPC.
local probe = type(...) == 'table' and ... or require('workspace_poc.probe')
local M = {}

local function git_args(args)
  local result = { 'git', '--no-pager', '--no-optional-locks' }
  vim.list_extend(result, args)
  return result
end

local function clean_environment()
  local env = {}
  for key, value in pairs(vim.fn.environ()) do
    if not key:match('^GIT_') then env[key] = value end
  end
  return env
end
M.env = clean_environment

local function output(result)
  if result.code == 0 then return result.stdout or '' end
  if result.code == 124 then return nil, 'Git command timed out' end
  local err = vim.trim(result.stderr or '')
  return nil, err ~= '' and err or ('Git exited with code ' .. result.code)
end

local function run(args, parse, callback, timeout)
  local opts = { text = false, env = clean_environment(), clear_env = true }
  if callback then
    probe.run(git_args(args), timeout, function(result)
      local data, failure = output(result)
      if data then return callback(parse(data)) end
      callback(nil, failure)
    end, opts)
    return
  end
  opts.timeout = timeout
  local ok, process = pcall(vim.system, git_args(args), opts)
  if not ok then return nil, tostring(process) end
  local data, err = output(process:wait())
  if not data then return nil, err end
  return parse(data)
end

local function unchanged(data) return data end

local function nul_records(data)
  local out = {}
  local start = 1
  while start <= #data do
    local finish = data:find('\0', start, true)
    if not finish then break end
    out[#out + 1] = data:sub(start, finish - 1)
    start = finish + 1
  end
  return out
end

local function parse_status(data)
  local result = { staged = 0, unstaged = 0, untracked = 0, conflicted = 0, total = 0, files = {} }
  local records = nul_records(data)
  local changed = {}
  local i = 1
  while i <= #records do
    local rec = records[i]
    local kind = rec:sub(1, 1)
    local file = {}
    if kind == '1' then
      local xy, path = rec:match('^1 (%S+) %S+ %S+ %S+ %S+ %S+ %S+ (.*)$')
      file.path, file.status = path, xy
    elseif kind == '2' then
      local xy, path = rec:match('^2 (%S+) %S+ %S+ %S+ %S+ %S+ %S+ %S+ (.*)$')
      file.path, file.status = path, xy
      -- In -z mode the following record is the original rename/copy path.
      i = i + 1
      file.original_path = records[i]
    elseif kind == 'u' then
      local xy, path = rec:match('^u (%S+) %S+ %S+ %S+ %S+ %S+ %S+ %S+ %S+ %S+ (.*)$')
      file.path, file.status, file.conflicted = path, xy, true
      result.conflicted = result.conflicted + 1
    elseif kind == '?' or kind == '!' then
      file.path, file.status = rec:sub(3), kind == '?' and '??' or '!!'
      file.untracked = kind == '?'
      if kind == '!' then
        file.ignored = true
        result.ignored = (result.ignored or 0) + 1
      else
        result.untracked = result.untracked + 1
      end
    end
    if file.path then
      result.files[#result.files + 1] = file
      if not changed[file.path] then
        changed[file.path] = true
        result.total = result.total + 1
      end
      if not file.untracked and not file.ignored and not file.conflicted then
        if file.status:sub(1, 1) ~= '.' then result.staged = result.staged + 1 end
        if file.status:sub(2, 2) ~= '.' then result.unstaged = result.unstaged + 1 end
      end
    end
    i = i + 1
  end
  return result
end

local function status_args(path, include_ignored)
  local args = { '-C', path, 'status', '--porcelain=v2', '-z', '--untracked-files=all', '--ignore-submodules=none' }
  table.insert(args, 1, 'core.fsmonitor=false')
  table.insert(args, 1, '-c')
  if include_ignored then
    args[#args + 1] = '--ignored=matching'
  end
  return args
end

function M.status(path, callback)
  return run(status_args(path), parse_status, callback, 5000)
end

local function parse_worktrees(data)
  local records = nul_records(data)
  local result, item = {}, nil
  for _, line in ipairs(records) do
    if line:match('^worktree ') then
      if item then result[#result + 1] = item end
      item = { path = line:sub(10) }
    elseif item then
      local key, value = line:match('^([^ ]+) ?(.*)$')
      if key == 'HEAD' then item.head = value
      elseif key == 'branch' then item.branch = value:gsub('^refs/heads/', '')
      elseif key == 'detached' then item.detached = true
      elseif key == 'bare' then item.bare = true
      elseif key == 'locked' then item.locked = value ~= '' and value or true
      elseif key == 'prunable' then item.prunable = value ~= '' and value or true end
    end
  end
  if item then result[#result + 1] = item end
  if result[1] then result[1].primary = true end
  return result
end

function M.list_worktrees(root, callback)
  return run({ '-C', root, 'worktree', 'list', '--porcelain', '-z' }, parse_worktrees, callback, 5000)
end

local function tracked_diff_args(path, cached)
  local args = { '-C', path, '-c', 'core.fsmonitor=false', 'diff', '--no-ext-diff', '--no-textconv', '--no-color' }
  if cached then args[#args + 1] = '--cached' end
  return args
end

function M.review(path, callback)
  local pending, values, failure = 4, {}, nil
  local function got(key, value, err)
    values[key], failure = value, failure or err
    pending = pending - 1
    if pending ~= 0 then return end
    if failure then return callback(nil, failure) end
    callback(values)
  end
  run({ '-C', path, 'rev-parse', '--show-toplevel' }, function(data)
    return (data:gsub('\n$', ''))
  end, function(root, err)
    got('root', root, err)
  end, 5000)
  M.status(path, function(data, err) got('status', data, err) end)
  run(tracked_diff_args(path, true), unchanged, function(data, err) got('staged_diff', data, err) end, 5000)
  run(tracked_diff_args(path, false), unchanged, function(data, err) got('unstaged_diff', data, err) end, 5000)
end

local function common_identity(common)
  local canonical = vim.uv.fs_realpath(common)
  if not canonical then return nil, 'Cannot resolve Git common directory' end
  local stat = vim.uv.fs_stat(canonical)
  if not stat or stat.type ~= 'directory' then return nil, 'Git common directory is unavailable' end
  return { path = canonical, dev = stat.dev, ino = stat.ino }
end

local function identity_from_common(path)
  local common, err = run({ '-C', path, 'rev-parse', '--path-format=absolute', '--git-common-dir' }, function(data)
    return (data:gsub('\n$', ''))
  end, nil, 5000)
  if not common then return nil, err end
  return common_identity(common)
end

function M.repository_identity(path)
  assert(type(path) == 'string' and path ~= '', 'Git path required')
  return identity_from_common(path)
end

local function same_repo(a, b)
  return a and b and a.path == b.path and a.dev == b.dev and a.ino == b.ino
end

local function identity_fields(path, branch)
  local ref = 'refs/heads/' .. branch
  local valid, valid_err = run({ '-C', path, 'check-ref-format', ref }, unchanged, nil, 5000)
  if not valid then return nil, valid_err or 'Invalid local branch name: ' .. branch end
  local repo, repo_err = identity_from_common(path)
  if not repo then return nil, repo_err end
  local git_dir, dir_err = run({ '-C', path, 'rev-parse', '--absolute-git-dir' }, function(data)
    return (data:gsub('\n$', ''))
  end, nil, 5000)
  if not git_dir then return nil, dir_err end
  git_dir = vim.uv.fs_realpath(git_dir)
  if not git_dir then return nil, 'Cannot resolve Git directory' end
  local oid, oid_err = run({ '-C', path, 'show-ref', '--verify', '--hash', ref }, function(data)
    return (data:gsub('[\r\n]+$', ''))
  end, nil, 5000)
  if not oid then return nil, oid_err or ('Local branch does not exist: ' .. branch) end
  return { path = repo.path, dev = repo.dev, ino = repo.ino, git_dir = git_dir, branch = branch, ref = ref, oid = oid }
end

function M.branch_identity(path, branch)
  assert(type(path) == 'string' and path ~= '', 'Git path required')
  assert(type(branch) == 'string' and branch ~= '' and not branch:find('[%z\r\n]'), 'Valid branch name required')
  return identity_fields(path, branch)
end

function M.archive_worktree(primary, target)
  assert(type(primary) == 'string' and type(target) == 'string', 'Primary and target paths required')
  local items, err = M.list_worktrees(primary)
  if not items then return nil, err end
  local primary_real = vim.uv.fs_realpath(primary)
  local target_real = vim.uv.fs_realpath(target)
  if not primary_real or not target_real then return nil, 'Worktree path no longer exists' end
  local found_primary, found_target
  for _, item in ipairs(items) do
    local listed_real = vim.uv.fs_realpath(item.path)
    if item.primary then found_primary = item end
    if listed_real == target_real then found_target = item end
  end
  if not found_primary or vim.uv.fs_realpath(found_primary.path) ~= primary_real then
    return nil, 'Primary worktree changed. Refresh and try again'
  end
  local primary_identity, primary_identity_err = identity_from_common(found_primary.path)
  if not primary_identity then return nil, primary_identity_err end
  if not found_target then return nil, 'Worktree is no longer registered' end
  if found_target.primary then return nil, 'Cannot remove the primary worktree' end
  if found_target.detached then return nil, 'Cannot remove a detached worktree' end
  if not found_target.branch then return nil, 'Worktree has no local branch ref' end
  local target_stat = vim.uv.fs_stat(found_target.path)
  if not target_stat or target_stat.type ~= 'directory' then return nil, 'Worktree path is unavailable' end
  if found_target.locked then return nil, 'Unlock the worktree before removing it' end
  if found_target.prunable then return nil, 'Prune state changed; refresh the worktree list' end
  local dirty, status_err = run(status_args(found_target.path, true), parse_status, nil, 5000)
  if not dirty then return nil, status_err end
  if dirty.total > 0 then return nil, 'Worktree contains tracked, untracked, or ignored files' end
  local index_output, index_err = run({ '-C', found_target.path, 'ls-files', '-v', '-z' }, unchanged, nil, 5000)
  if not index_output then return nil, index_err end
  for _, record in ipairs(nul_records(index_output)) do
    local tag = record:sub(1, 1)
    if tag:match('%l') or tag == 'S' then
      return nil, 'Worktree contains assume-unchanged or skip-worktree index entries'
    end
  end
  local staged_entries, entries_err = run({ '-C', found_target.path, 'ls-files', '--stage', '-z' }, unchanged, nil, 5000)
  if not staged_entries then return nil, entries_err end
  for _, record in ipairs(nul_records(staged_entries)) do
    if record:match('^160000 ') then
      return nil, 'Worktree contains submodules that cannot be safely archived'
    end
  end
  local branch_identity, branch_err = identity_fields(found_primary.path, found_target.branch)
  if not branch_identity then return nil, branch_err or 'Worktree branch ref could not be verified' end
  if not same_repo(primary_identity, branch_identity) then return nil, 'Primary repository changed during verification' end
  if branch_identity.oid ~= found_target.head then return nil, 'Worktree branch changed; refresh and try again' end
  local target_now = vim.uv.fs_stat(found_target.path)
  if vim.uv.fs_realpath(found_target.path) ~= target_real or not target_now
      or target_now.dev ~= target_stat.dev or target_now.ino ~= target_stat.ino then
    return nil, 'Worktree path changed during verification'
  end

  -- Keep Git's per-worktree HEAD and index registered while archiving. Removing
  -- the registration can discard commits or staged blobs created after the
  -- preflight, even when the checkout's files are preserved.
  local parent = vim.fs.dirname(target_real)
  local private, mkdir_err = vim.uv.fs_mkdtemp(parent .. '/.workspace-poc-kept-XXXXXX')
  if not private then return nil, 'Cannot create private worktree staging directory: ' .. tostring(mkdir_err) end
  local archive = private .. '/kept'

  local locked, lock_err = run({ '-C', found_primary.path, 'worktree', 'lock', '--reason',
    'Archived by workspace manager', '--', target_real }, unchanged)
  if not locked then
    vim.uv.fs_rmdir(private)
    return nil, 'Cannot protect Git worktree metadata before archiving: ' .. tostring(lock_err)
  end

  local current_stat = vim.uv.fs_lstat(target_real)
  if not current_stat or current_stat.type ~= 'directory'
      or current_stat.dev ~= target_stat.dev or current_stat.ino ~= target_stat.ino then
    vim.uv.fs_rmdir(private)
    return nil, 'Worktree path changed after Git metadata was locked. It remains locked at ' .. target_real
  end
  local archive_stat, archive_err, archive_code = vim.uv.fs_lstat(archive)
  if archive_stat or archive_code ~= 'ENOENT' then
    vim.uv.fs_rmdir(private)
    return nil, 'Archive destination is unexpectedly occupied. The worktree remains locked at ' .. target_real
      .. ': ' .. tostring(archive_err)
  end
  local latest_trees, latest_err = M.list_worktrees(found_primary.path)
  if not latest_trees then
    vim.uv.fs_rmdir(private)
    return nil, 'Cannot verify locked worktree before archiving: ' .. tostring(latest_err)
  end
  local source_registered, archive_registered = false, false
  for _, item in ipairs(latest_trees) do
    local listed_real = vim.uv.fs_realpath(item.path)
    if listed_real == target_real and item.locked then source_registered = true end
    if item.path == archive or listed_real == archive then archive_registered = true end
  end
  if not source_registered or archive_registered then
    vim.uv.fs_rmdir(private)
    return nil, 'Git worktree registration changed after locking. Inspect the locked checkout at ' .. target_real
  end

  local moved, move_err = vim.uv.fs_rename(target_real, archive)
  if not moved then
    vim.uv.fs_rmdir(private)
    return nil, 'Could not move worktree into archive. The checkout remains locked at ' .. target_real
      .. ': ' .. tostring(move_err)
  end

  local archived_stat = vim.uv.fs_lstat(archive)
  if not archived_stat or archived_stat.type ~= 'directory'
      or archived_stat.dev ~= target_stat.dev or archived_stat.ino ~= target_stat.ino then
    return nil, 'Worktree moved, but its archive could not be verified. Inspect ' .. archive
  end

  -- Git repair discovers the admin directory through a path lookup. If the
  -- primary checkout was replaced between the rename and repair, that lookup
  -- can select another repository's same-named worktree metadata. Leave the
  -- original locked registration at its old path for deliberate recovery.
  return true, archive
end

function M.delete_branch(root, branch, expected)
  assert(type(root) == 'string' and root ~= '', 'Git path required')
  assert(type(branch) == 'string' and branch ~= '' and not branch:find('[%z\r\n]'), 'Valid branch name required')
  local identity, identity_err = identity_fields(root, branch)
  if not identity then return nil, identity_err end
  if expected and (not same_repo(identity, expected) or identity.git_dir ~= expected.git_dir
      or identity.branch ~= expected.branch or identity.ref ~= expected.ref or identity.oid ~= expected.oid) then
    return nil, 'Repository or branch changed since confirmation'
  end
  -- Keep native branch -d behavior (upstream merge fallback, linked-worktree
  -- state checks, and branch config cleanup), while rejecting a changed tip
  -- from inside Git's prepared ref transaction, when its ref lock is held.
  local original_hook, hook_path_err = run({ '-C', root, '--git-dir=' .. identity.git_dir,
    'rev-parse', '--path-format=absolute', '--git-path', 'hooks/reference-transaction' }, function(data)
    return (data:gsub('[\r\n]+$', ''))
  end)
  if not original_hook then return nil, hook_path_err end
  if original_hook == '' then return nil, 'Cannot resolve reference-transaction hook path' end

  local temp_root = vim.fn.fnamemodify(vim.env.TMPDIR or '/tmp', ':p')
  local hook_dir, hook_dir_err = vim.uv.fs_mkdtemp(temp_root .. '/workspace-poc-ref-XXXXXX')
  if not hook_dir then return nil, 'Cannot create temporary Git hook directory: ' .. tostring(hook_dir_err) end
  local hook_path = hook_dir .. '/reference-transaction'
  local function shell_quote(value)
    return "'" .. value:gsub("'", "'\\''") .. "'"
  end
  local chain = vim.fn.executable(original_hook) == 1 and ('\nunset GIT_CONFIG_PARAMETERS\n' .. shell_quote(original_hook) .. ' "$@"\nchain_status=$?\n') or '\nchain_status=0\n'
  local script = table.concat({
    '#!/bin/sh',
    'valid=1',
    'if [ "$1" = prepared ]; then',
    '  common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=',
    '  stat_id=$(stat -L -f "%d %i" "$common" 2>/dev/null) || stat_id=',
    '  [ "$stat_id" = ' .. shell_quote(tostring(identity.dev) .. ' ' .. tostring(identity.ino))
      .. ' ] || stat_id=$(stat -L -c "%d %i" "$common" 2>/dev/null) || stat_id=',
    '  [ "$stat_id" = ' .. shell_quote(tostring(identity.dev) .. ' ' .. tostring(identity.ino)) .. ' ] || valid=0',
    '  actual=$(git show-ref --verify --hash ' .. shell_quote(identity.ref) .. ' 2>/dev/null) || actual=',
    '  [ "$actual" = ' .. shell_quote(identity.oid) .. ' ] || valid=0',
    'fi',
    chain,
    '[ "$chain_status" -eq 0 ] || exit "$chain_status"',
    '[ "$valid" -eq 1 ] || { echo "Repository or branch changed since confirmation" >&2; exit 1; }',
    'exit 0',
    '',
  }, '\n')
  local fd, open_err = vim.uv.fs_open(hook_path, 'w', 493)
  if not fd then vim.uv.fs_rmdir(hook_dir); return nil, 'Cannot create temporary Git hook: ' .. tostring(open_err) end
  local wrote, write_err = vim.uv.fs_write(fd, script, -1)
  local closed, close_err = vim.uv.fs_close(fd)
  if not wrote or not closed then
    vim.uv.fs_unlink(hook_path); vim.uv.fs_rmdir(hook_dir)
    return nil, 'Cannot write temporary Git hook: ' .. tostring(write_err or close_err)
  end
  if vim.fn.executable(hook_path) ~= 1 then
    vim.uv.fs_unlink(hook_path); vim.uv.fs_rmdir(hook_dir)
    return nil, 'Temporary Git hook is not executable'
  end

  local ok, deleted, err = pcall(run, { '-C', root, '--git-dir=' .. identity.git_dir,
    '-c', 'core.hooksPath=' .. hook_dir, 'branch', '-d', '--', branch }, unchanged)
  vim.uv.fs_unlink(hook_path)
  vim.uv.fs_rmdir(hook_dir)
  if not ok then return nil, tostring(deleted) end
  if not deleted then return nil, err end
  return true
end

M._parse_status = parse_status
return M
