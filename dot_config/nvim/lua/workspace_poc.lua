-- Phase 0 only: validate a persistent tmux viewport and child RPC.
-- tmux session options are the discovery source; there is no registry yet.
local M = {}

local uv = vim.uv
local socket_name = vim.env.NVIM_WORKSPACE_TMUX_SOCKET or 'nvim-workspaces-poc'
local socket_dir = vim.env.NVIM_WORKSPACE_SOCKET_DIR or ('/tmp/nvim-workspaces-' .. uv.getuid())
local active_id
local sidebar_buf
local sidebar_win
local viewport_win
local viewport_buf
local viewport_job
local rows = {}

local function tmux(args)
  local cmd = { 'tmux', '-L', socket_name }
  vim.list_extend(cmd, args)
  return vim.system(cmd, { text = true }):wait(5000)
end

local function ensure_socket_dir()
  local stat = uv.fs_stat(socket_dir)
  if not stat then
    assert(uv.fs_mkdir(socket_dir, 448), 'cannot create private socket directory')
    stat = uv.fs_stat(socket_dir)
  end
  assert(stat.type == 'directory' and stat.uid == uv.getuid() and bit.band(stat.mode, 63) == 0,
    'socket directory must be owned by you and inaccessible to other users: ' .. socket_dir)
end

local function identity(path)
  local real = uv.fs_realpath(path)
  assert(real and uv.fs_stat(real).type == 'directory', 'directory does not exist: ' .. path)
  local id = vim.fn.sha256(real):sub(1, 12)
  return id, real, 'ws-' .. id, socket_dir .. '/' .. id .. '.sock'
end

local function sessions()
  local result = tmux { 'list-sessions', '-F', '#{session_name}\t#{@workspace_path}' }
  if result.code ~= 0 then return {} end
  local found = {}
  for line in result.stdout:gmatch('[^\n]+') do
    local name, path = line:match('^([^\t]+)\t(.+)$')
    local id = name and name:match('^ws%-(%x+)$')
    if id and path then
      found[#found + 1] = { id = id, name = name, path = path, socket = socket_dir .. '/' .. id .. '.sock' }
    end
  end
  table.sort(found, function(a, b) return a.path < b.path end)
  return found
end

local function socket_alive(path)
  if not uv.fs_stat(path) then return false end
  local ok, channel = pcall(vim.fn.sockconnect, 'pipe', path, { rpc = true })
  if not ok or channel <= 0 then return false end
  local alive = pcall(vim.rpcrequest, channel, 'nvim_get_api_info')
  vim.fn.chanclose(channel)
  return alive
end

local function refresh()
  if not sidebar_buf or not vim.api.nvim_buf_is_valid(sidebar_buf) then return end
  local lines = { ' WORKSPACES', '', ' a add directory', ' r refresh', ' <CR> attach', ' <C-g><C-g> sidebar', '' }
  rows = {}
  local found = sessions()
  for _, item in ipairs(found) do
    local line = #lines + 1
    rows[line] = item
    lines[line] = string.format(' %s %s %s', item.id == active_id and '●' or '○',
      vim.fn.fnamemodify(item.path, ':t'), socket_alive(item.socket) and 'ready' or 'starting')
  end
  if #found == 0 then lines[#lines + 1] = ' (none)' end
  vim.bo[sidebar_buf].modifiable = true
  vim.api.nvim_buf_set_lines(sidebar_buf, 0, -1, false, lines)
  vim.bo[sidebar_buf].modifiable = false
end

local function detach_viewport()
  if viewport_job then
    pcall(vim.fn.jobstop, viewport_job)
    viewport_job = nil
  end
  if viewport_buf and vim.api.nvim_buf_is_valid(viewport_buf) then
    if viewport_win and vim.api.nvim_win_is_valid(viewport_win) then
      vim.api.nvim_win_set_buf(viewport_win, vim.api.nvim_create_buf(false, true))
    end
    pcall(vim.api.nvim_buf_delete, viewport_buf, { force = true })
  end
  viewport_buf = nil
end

local function switch(item)
  if not item then return end
  if not viewport_win or not vim.api.nvim_win_is_valid(viewport_win) then return end
  detach_viewport()
  active_id = item.id
  vim.api.nvim_set_current_win(viewport_win)
  viewport_buf = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_win_set_buf(viewport_win, viewport_buf)
  local attached_buf = viewport_buf
  -- The parent may itself run inside tmux. Clear its client marker for this attachment.
  viewport_job = vim.fn.termopen({ 'env', '-u', 'TMUX', 'tmux', '-L', socket_name, 'attach-session', '-t', item.name }, {
    on_exit = function()
      vim.schedule(function()
        if active_id == item.id and viewport_buf == attached_buf then
          active_id = nil
          refresh()
        end
      end)
    end,
  })
  vim.keymap.set('t', '<C-g><C-g>', function()
    vim.cmd.stopinsert()
    if sidebar_win and vim.api.nvim_win_is_valid(sidebar_win) then vim.api.nvim_set_current_win(sidebar_win) end
  end, { buffer = viewport_buf, desc = 'Focus workspace sidebar' })
  vim.cmd.startinsert()
  refresh()
end

local function add(path)
  ensure_socket_dir()
  local id, real, name, socket = identity(path)
  local existing = tmux { 'has-session', '-t', name }
  if existing.code == 0 then
    for _, item in ipairs(sessions()) do
      if item.id == id then switch(item); return end
    end
    error('existing tmux session lacks matching workspace metadata: ' .. name)
  end
  if uv.fs_stat(socket) and not socket_alive(socket) then assert(uv.fs_unlink(socket), 'cannot remove stale RPC socket') end
  local child_command = table.concat({
    'env -u NVIM', 'NVIM_ROLE=child', vim.fn.shellescape(vim.v.progpath), '--listen', vim.fn.shellescape(socket),
  }, ' ')
  local result = tmux { 'new-session', '-d', '-s', name, '-c', real, '-n', 'editor', child_command }
  assert(result.code == 0, result.stderr)
  result = tmux { 'set-option', '-t', name, '@workspace_path', real }
  assert(result.code == 0, result.stderr)
  refresh()
  for _, item in ipairs(sessions()) do
    if item.id == id then switch(item); return end
  end
end

local function status()
  local item
  for _, found in ipairs(sessions()) do
    if found.id == active_id then item = found; break end
  end
  if not item then return vim.notify('No active workspace', vim.log.levels.WARN) end
  local ok, channel = pcall(vim.fn.sockconnect, 'pipe', item.socket, { rpc = true })
  if not ok or channel <= 0 then return vim.notify('Child RPC socket unavailable', vim.log.levels.WARN) end
  local success, result = pcall(vim.rpcrequest, channel, 'nvim_exec_lua', [[
    return { cwd = vim.fn.getcwd(), file = vim.api.nvim_buf_get_name(0),
      modified = vim.bo.modified, pid = vim.fn.getpid() }
  ]], {})
  vim.fn.chanclose(channel)
  if success then
    vim.notify(vim.inspect(result))
  else
    vim.notify('Child RPC failed: ' .. tostring(result), vim.log.levels.ERROR)
  end
end

function M.setup()
  assert(vim.fn.executable('tmux') == 1, 'workspace proof of concept requires tmux')
  ensure_socket_dir()
  vim.o.number = false
  vim.o.laststatus = 2
  vim.o.mouse = 'a'
  sidebar_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(sidebar_buf, 'workspace-poc://sidebar')
  vim.bo[sidebar_buf].buftype = 'nofile'
  vim.bo[sidebar_buf].bufhidden = 'hide'
  vim.api.nvim_win_set_buf(0, sidebar_buf)
  sidebar_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_width(sidebar_win, 30)
  vim.cmd.vsplit()
  viewport_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(viewport_win, vim.api.nvim_create_buf(false, true))
  vim.api.nvim_set_current_win(sidebar_win)
  vim.keymap.set('n', '<CR>', function() switch(rows[vim.api.nvim_win_get_cursor(0)[1]]) end,
    { buffer = sidebar_buf, desc = 'Attach workspace' })
  vim.keymap.set('n', 'a', function()
    vim.ui.input({ prompt = 'Workspace directory: ', default = vim.fn.getcwd() }, function(path)
      if path and path ~= '' then
        local ok, err = pcall(add, path)
        if not ok then vim.notify(err, vim.log.levels.ERROR) end
      end
    end)
  end, { buffer = sidebar_buf, desc = 'Add workspace' })
  vim.keymap.set('n', 'r', refresh, { buffer = sidebar_buf, desc = 'Refresh workspaces' })
  vim.api.nvim_create_user_command('WorkspacePocAdd', function(opts) add(opts.args) end,
    { nargs = 1, complete = 'dir' })
  vim.api.nvim_create_user_command('WorkspacePocRefresh', refresh, {})
  vim.api.nvim_create_user_command('WorkspacePocStatus', status, {})
  vim.api.nvim_create_autocmd('VimResized', { callback = function() refresh() end })
  vim.api.nvim_create_autocmd('VimLeavePre', { callback = detach_viewport })
  refresh()
end

return M
