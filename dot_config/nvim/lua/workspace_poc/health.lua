-- Refresh the runtime snapshot independently of sidebar rendering.
local M = {}
local uv = vim.uv
local probe = require('workspace_poc.probe')
local git = require('workspace_poc.git')
local timeout = 1000
local interval = 1000
local editor_interval = 2500
local git_interval = 5000

function M.project(path)
  local parent = vim.fs.dirname(path)
  return {
    key = parent,
    name = vim.fs.basename(parent),
    label = vim.fs.basename(path),
    git = false,
    main_path = parent,
  }
end

local function probe_git(path, callback)
  local opts = { text = true, clear_env = true, env = git.env() }
  probe.run({ 'git', '-C', path, 'rev-parse', '--path-format=absolute', '--git-common-dir' }, timeout, function(common)
    local metadata = M.project(path)
    if common.code == 128 then return callback(metadata) end
    if common.code ~= 0 then return callback(nil) end
    metadata.key = vim.trim(common.stdout)
    metadata.main_path = vim.fs.dirname(metadata.key)
    metadata.name = vim.fs.basename(metadata.main_path)
    metadata.git = true
    probe.run({ 'git', '-C', path, 'symbolic-ref', '--quiet', '--short', 'HEAD' }, timeout, function(branch)
      if branch.code == 0 then metadata.label = vim.trim(branch.stdout) end
      callback((branch.code == 0 or branch.code == 1) and metadata or nil)
    end, opts)
  end, opts)
end

local function parse_windows(stdout, socket_dir)
  local sessions = {}
  for line in stdout:gmatch('[^\n]+') do
    local name, window_id, window, agent, path, workspace_id, owner =
      line:match('^([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]*)\t([^\t]+)\t([^\t]*)\t(.*)$')
    local id = name and (name:match('^ws%-(%x+)$') or name:match('^wa%-(%x+)%-'))
    local dedicated = name and name:match('^wa%-')
    if id and id ~= vim.fn.sha256(path):sub(1, 12) then path = uv.fs_realpath(path) or path end
    if id and id == vim.fn.sha256(path):sub(1, 12)
      and (not dedicated or workspace_id == id and name == 'wa-' .. id .. '-' .. owner) then
      local item = sessions[id]
      if not item then
        item = { id = id, name = name, path = path, socket = vim.fs.joinpath(socket_dir, id .. '.sock'), windows = {} }
        sessions[id] = item
      end
      if dedicated then
        item.agent_sessions = item.agent_sessions or {}
        item.agent_sessions[owner] = name
        if agent == owner then item.windows[window] = agent end
      else
        item.windows[window] = agent ~= '' and agent or true
        item.workspace_running = true
        if window == 'editor' then item.editor_window = window_id end
      end
    end
  end
  return sessions
end

function M.start(opts)
  local running = true
  local pending = false
  local rerun = false
  local force_rerun = false
  local render_pending = false
  local previous_windows, previous_records
  local windows = {}
  local had_server = false
  local snapshot = { items = {}, status = 'checking' }
  local by_id = {}
  local timer = uv.new_timer()

  local function changed()
    if not running or render_pending then return end
    render_pending = true
    vim.schedule(function()
      render_pending = false
      if running then opts.on_change() end
    end)
  end

  local function update_editor(item)
    local window = item.editor_window
    if not window or item.editor_pending or uv.now() < (item.editor_due or 0) then return end
    item.editor_pending = true
    opts.probe_editor(item, function(connected)
      if not running or by_id[item.id] ~= item or item.editor_window ~= window then return end
      item.editor_pending = false
      item.editor_due = uv.now() + editor_interval
      local status = connected and 'connected' or 'disconnected'
      if item.editor_status ~= status then
        item.editor_status = status
        changed()
      end
    end)
  end

  local function update_git(item, force)
    if item.git_pending or (not force and uv.now() < (item.git_due or 0)) then return end
    item.git_pending = true
    probe_git(item.path, function(metadata)
      if not running or by_id[item.id] ~= item then return end
      if metadata and not vim.deep_equal(item.project, metadata) then
        item.project = metadata
        changed()
      end
      local function finish(status)
        if not running or by_id[item.id] ~= item then return end
        item.git_pending = false
        item.git_due = uv.now() + git_interval
        local count = status and not item.path_missing and status.total or nil
        if item.git_dirty_count ~= count then
          item.git_dirty_count = count
          changed()
        end
      end
      if metadata and metadata.git then
        git.status(item.path, finish)
      else
        finish()
      end
    end)
  end

  local function replace_items(records)
    local items, next_by_id = {}, {}
    local paths = {}
    for id, record in pairs(records) do paths[id] = record.path end
    for id, found in pairs(windows) do paths[id] = found.path end
    for id, path in pairs(paths) do
      local record, found = records[id], windows[id]
      local window = found and found.editor_window
      local item = by_id[id]
      if not item or item.path ~= path then
        item = { id = id, path = path, name = 'ws-' .. id, socket = vim.fs.joinpath(opts.socket_dir, id .. '.sock'),
          project = record and record.project or M.project(path) }
      end
      item.registered = record ~= nil
      item.running = found and found.workspace_running or false
      item.windows = found and found.windows or {}
      item.agent_sessions = found and found.agent_sessions or {}
      if item.editor_window ~= window then
        item.editor_window = window
        item.editor_pending = false
        item.editor_due = nil
        item.editor_status = nil
      end
      next_by_id[id] = item
      items[#items + 1] = item
    end
    table.sort(items, function(a, b) return a.path < b.path end)
    by_id, snapshot.items = next_by_id, items
  end

  local poll
  poll = function(force, requested)
    if not running then return end
    if pending then
      rerun = rerun or requested
      force_rerun = force_rerun or force
      return
    end
    pending = true
    probe.run({ 'tmux', '-L', opts.socket_name, 'list-windows', '-a', '-F',
      '#{session_name}\t#{window_id}\t#{window_name}\t#{@workspace_agent_id}\t#{@workspace_path}\t#{@workspace_id}\t#{@workspace_agent_owner}' }, timeout, function(result)
      pending = false
      if not running then return end
      local missing = result.stderr and (result.stderr:find('no server running', 1, true)
        or result.stderr:find('(No such file or directory)', 1, true))
      local status = result.code == 0 and 'connected' or 'disconnected'
      if status == 'connected' then had_server = true end
      if missing and not had_server then status = 'empty' end
      local changed_windows = false
      if status == 'connected' or missing then
        local stdout = status == 'connected' and result.stdout or ''
        if previous_windows ~= stdout then
          previous_windows = stdout
          windows = parse_windows(stdout, opts.socket_dir)
          changed_windows = true
        end
      end
      local records, registry_error = opts.read_registry()
      if snapshot.registry_error ~= registry_error then
        snapshot.registry_error = registry_error
        changed()
      end
      if changed_windows or records and not vim.deep_equal(previous_records, records) then
        previous_records = records or previous_records
        replace_items(previous_records or {})
        changed()
      end
      if snapshot.status ~= status then
        snapshot.status = status
        changed()
      end
      for _, item in ipairs(snapshot.items) do
        local stat = uv.fs_stat(item.path)
        local path_missing = not stat or stat.type ~= 'directory'
        if item.path_missing ~= path_missing then
          item.path_missing = path_missing
          changed()
        end
        if not path_missing then
          update_git(item, force)
        elseif item.git_dirty_count then
          item.git_dirty_count = nil
          changed()
        end
        if status == 'connected' then update_editor(item) end
      end
      if rerun then
        local next_force = force_rerun
        rerun, force_rerun = false, false
        poll(next_force, true)
      end
    end)
  end

  timer:start(0, interval, vim.schedule_wrap(function() poll(false) end))
  return {
    snapshot = snapshot,
    request = function(force) poll(force == true, true) end,
    close = function()
      running = false
      timer:stop()
      timer:close()
    end,
  }
end

return M
