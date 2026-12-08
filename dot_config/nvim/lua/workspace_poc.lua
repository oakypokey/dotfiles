-- Incremental prototype: persistent child viewports, RPC, and Git worktree creation.
-- tmux session options are the discovery source; there is no registry yet.
local M = {}

local uv = vim.uv
local agents = require('workspace_poc.agents')
local config_dir = vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2)))
local socket_name = vim.env.NVIM_WORKSPACE_TMUX_SOCKET or 'nvim-workspaces-poc'
local socket_dir = vim.env.NVIM_WORKSPACE_SOCKET_DIR or ('/tmp/nvim-workspaces-' .. uv.getuid())
local active_id
local sidebar_buf
local sidebar_win
local viewport_win
local viewport_buf
local viewport_job
local rows = {}
local collapsed = {}
local sidebar_collapsed = false
local agent_seen = {}
local snacks
local window_poller
local window_poll_pending = false
local window_signature
local refresh
local sidebar_ns = vim.api.nvim_create_namespace('workspace_poc_sidebar')
local marquee_timer
local marquee_tick = 0
local marquee_rows = {}
local agent_symbol = '◆'

local highlight_links = {
  Header = 'Title',
  Hint = 'Comment',
  Project = 'Directory',
  Active = 'Title',
  Muted = 'Comment',
  Starting = 'DiagnosticHint',
  Working = 'DiagnosticInfo',
  Attention = 'DiagnosticWarn',
  Error = 'DiagnosticError',
  Finished = 'String',
}

local function setup_highlights()
  for name, link in pairs(highlight_links) do
    vim.api.nvim_set_hl(0, 'WorkspacePoc' .. name, { default = true, link = link })
  end
end

local function setup_snacks()
  local ok, plugin = pcall(require, 'snacks')
  if not ok then
    vim.pack.add { require('util.github')('folke/snacks.nvim') }
    plugin = require('snacks')
  end
  plugin.setup { input = {}, picker = {} }
  snacks = plugin
end

local function fit(text, width)
  if vim.fn.strdisplaywidth(text) <= width then return text end
  local clipped = ''
  for index = 0, vim.fn.strchars(text) - 1 do
    local next_char = vim.fn.strcharpart(text, index, 1)
    if vim.fn.strdisplaywidth(clipped .. next_char .. '…') > width then break end
    clipped = clipped .. next_char
  end
  return clipped .. '…'
end

local function marquee_offset(text, width, tick)
  local last = 0
  while vim.fn.strdisplaywidth(vim.fn.strcharpart(text, last)) > width do last = last + 1 end
  local pause = 4
  local cycle = 2 * last + 2 * pause
  local position = tick % cycle
  if position < pause then return 0 end
  if position < pause + last then return position - pause + 1 end
  if position < 2 * pause + last then return last end
  return 2 * last + 2 * pause - position - 1
end

local function marquee_text(text, width, tick)
  if vim.fn.strdisplaywidth(text) <= width then return text end
  return fit(vim.fn.strcharpart(text, marquee_offset(text, width, tick)), width)
end

local function animate_sidebar()
  if sidebar_collapsed or not sidebar_buf or not vim.api.nvim_buf_is_valid(sidebar_buf) then return end
  marquee_tick = marquee_tick + 1
  for line, row in pairs(marquee_rows) do
    local value = row.prefix .. marquee_text(row.label, row.width, marquee_tick)
    if vim.api.nvim_buf_get_lines(sidebar_buf, line - 1, line, false)[1] ~= value then
      vim.bo[sidebar_buf].modifiable = true
      vim.api.nvim_buf_set_lines(sidebar_buf, line - 1, line, false, { value })
      vim.bo[sidebar_buf].modifiable = false
      vim.api.nvim_buf_clear_namespace(sidebar_buf, sidebar_ns, line - 1, line)
      if row.style then
        vim.api.nvim_buf_set_extmark(sidebar_buf, sidebar_ns, line - 1, 0,
          { end_col = #value, hl_group = row.style })
      end
      if row.marker_style then
        local column = assert(value:find(agent_symbol, 1, true)) - 1
        vim.api.nvim_buf_set_extmark(sidebar_buf, sidebar_ns, line - 1, column,
          { end_col = column + #agent_symbol, hl_group = row.marker_style })
      end
    end
  end
end

local function status_highlight(status)
  if status == 'starting' then return 'WorkspacePocStarting' end
  if status == 'awaiting_permission' then return 'WorkspacePocAttention' end
  if status == 'error' or status == 'disconnected' then return 'WorkspacePocError' end
  if status == 'working' then return 'WorkspacePocWorking' end
  if status == 'turn_finished' then return 'WorkspacePocFinished' end
  return 'WorkspacePocMuted'
end

local function tmux(args)
  local cmd = { 'tmux', '-L', socket_name }
  vim.list_extend(cmd, args)
  return vim.system(cmd, { text = true }):wait(5000)
end

local function window_snapshot()
  return { 'tmux', '-L', socket_name, 'list-windows', '-a', '-F',
    '#{session_name}:#{window_id}:#{window_name}:#{@workspace_agent_id}' }
end

local function remember_windows()
  local result = vim.system(window_snapshot(), { text = true }):wait(1000)
  if result then window_signature = result.code == 0 and result.stdout or '' end
end

local function watch_windows()
  window_poller = uv.new_timer()
  window_poller:start(2500, 2500, function()
    vim.schedule(function()
      if not window_poller or window_poll_pending then return end
      window_poll_pending = true
      vim.system(window_snapshot(), { text = true }, function(result)
        vim.schedule(function()
          window_poll_pending = false
          if not window_poller then return end
          local current = result.code == 0 and result.stdout or ''
          if current ~= window_signature then
            window_signature = current
            refresh()
          end
        end)
      end)
    end)
  end)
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

local function project_for(path)
  local common = vim.system({ 'git', '-C', path, 'rev-parse', '--path-format=absolute', '--git-common-dir' },
    { text = true }):wait(1000)
  if common.code == 0 then
    local git_dir = vim.trim(common.stdout)
    local project_path = vim.fn.fnamemodify(git_dir, ':h')
    local project_name = vim.fn.fnamemodify(project_path, ':t')
    local branch = vim.system({ 'git', '-C', path, 'symbolic-ref', '--quiet', '--short', 'HEAD' },
      { text = true }):wait(1000)
    return git_dir, project_name, branch.code == 0 and vim.trim(branch.stdout) or vim.fn.fnamemodify(path, ':t'), true, project_path
  end
  local parent = vim.fn.fnamemodify(path, ':h')
  return parent, vim.fn.fnamemodify(parent, ':t'), vim.fn.fnamemodify(path, ':t'), false, parent
end

local function observe_agent(item, agent)
  local key = item.id .. '--' .. agent.id
  local sequence = agent.sequence or 0
  local previous = agent_seen[key]
  agent_seen[key] = { sequence = sequence, status = agent.status }
  if previous == nil or (sequence == previous.sequence and agent.status == previous.status) then return end
  local name = type(agent.name) == 'string' and agent.name or agent.provider
  if agent.status == 'working' and previous.status ~= 'working' then
    vim.notify(name .. ' working in ' .. vim.fn.fnamemodify(item.path, ':t'))
  elseif agent.status == 'awaiting_permission' and previous.status ~= agent.status then
    vim.notify(name .. ' needs permission in ' .. vim.fn.fnamemodify(item.path, ':t'), vim.log.levels.WARN)
  elseif agent.status == 'turn_finished' and previous.status ~= agent.status then
    vim.notify(name .. ' turn finished in ' .. vim.fn.fnamemodify(item.path, ':t'))
  elseif (agent.status == 'error' or agent.status == 'disconnected') and previous.status ~= agent.status then
    vim.notify(name .. ' disconnected in ' .. vim.fn.fnamemodify(item.path, ':t'), vim.log.levels.ERROR)
  end
end

local function agent_priority(agent)
  local priority = { awaiting_permission = 3, error = 3, disconnected = 3, working = 2, turn_finished = 1 }
  local best = priority[agent.status] or 0
  for _, child in ipairs(agent.children or {}) do best = math.max(best, priority[child.status] or 0) end
  return best
end

refresh = function()
  if not sidebar_buf or not vim.api.nvim_buf_is_valid(sidebar_buf) then return end
  rows = { [1] = { kind = 'toggle' } }
  marquee_tick = 0
  marquee_rows = {}
  if sidebar_collapsed then
    local marker = ' ›'
    for _, item in ipairs(sessions()) do
      for _, agent in ipairs(agents.list(item)) do
        observe_agent(item, agent)
        local priority = agent_priority(agent)
        if priority == 3 then
          marker = ' ›!'
        elseif priority == 1 and marker == ' ›' then
          marker = ' ›✓'
        end
      end
    end
    vim.bo[sidebar_buf].modifiable = true
    vim.api.nvim_buf_set_lines(sidebar_buf, 0, -1, false, { marker })
    vim.bo[sidebar_buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(sidebar_buf, sidebar_ns, 0, -1)
    vim.api.nvim_buf_set_extmark(sidebar_buf, sidebar_ns, 0, 0,
      { end_col = #marker, hl_group = marker:find('!', 1, true) and 'WorkspacePocAttention' or 'WorkspacePocHeader' })
    remember_windows()
    return
  end
  local lines = {
    '  WORKSPACES             ‹',
    '  [a] Add   [w] Worktree',
    '  [A] Agent [e] Editor',
    '  [r] Refresh [b] Fold',
    '  : Parent   :: Child',
    '  ────────────────────────',
  }
  local styles = {
    [1] = 'WorkspacePocHeader',
    [2] = 'WorkspacePocHint',
    [3] = 'WorkspacePocHint',
    [4] = 'WorkspacePocHint',
    [5] = 'WorkspacePocHint',
    [6] = 'WorkspacePocMuted',
  }
  local agent_markers = {}
  local found = sessions()
  local groups = {}
  local total_agents, working_agents, attention_agents = 0, 0, 0
  for _, item in ipairs(found) do
    local key, name, label, is_git, main_path = project_for(item.path)
    if not groups[key] then groups[key] = { key = key, name = name, git = is_git, workspaces = {} } end
    if not groups[key].source or item.path == main_path or item.id == active_id then groups[key].source = item end
    item.label = label
    item.agent_states = agents.list(item)
    for _, agent in ipairs(item.agent_states) do
      observe_agent(item, agent)
      local priority = agent_priority(agent)
      groups[key].priority = math.max(groups[key].priority or 0, priority)
      total_agents = total_agents + 1
      if priority == 2 then working_agents = working_agents + 1 end
      if priority == 3 then attention_agents = attention_agents + 1 end
    end
    table.insert(groups[key].workspaces, item)
  end
  local ordered = {}
  for _, group in pairs(groups) do table.insert(ordered, group) end
  table.sort(ordered, function(a, b) return a.name:lower() < b.name:lower() end)
  for _, group in ipairs(ordered) do
    group.attention = ({ [1] = '✓', [2] = '◉', [3] = '!' })[group.priority]
    local line = #lines + 1
    rows[line] = { kind = 'project', key = group.key, source = group.source, git = group.git, name = group.name }
    local prefix = string.format('  %s ', collapsed[group.key] and '▸' or '▾')
    local suffix = group.attention and ' ' .. group.attention or ''
    lines[line] = prefix .. fit(group.name, 28 - vim.fn.strdisplaywidth(prefix .. suffix)) .. suffix
    styles[line] = group.priority == 3 and 'WorkspacePocAttention' or 'WorkspacePocProject'
    if not collapsed[group.key] then
      table.sort(group.workspaces, function(a, b) return a.label < b.label end)
      for _, item in ipairs(group.workspaces) do
        local workspace_line = #lines + 1
        rows[workspace_line] = { kind = 'workspace', item = item, git = group.git, name = group.name }
        local editor_exists = agents.has_editor(item)
        local editor_alive = editor_exists and socket_alive(item.socket)
        local marker = item.id == active_id and '●' or '○'
        local workspace_prefix = '    ' .. marker .. ' '
        lines[workspace_line] = workspace_prefix .. marquee_text(item.label, 22, marquee_tick)
        styles[workspace_line] = item.id == active_id and 'WorkspacePocActive' or 'WorkspacePocMuted'
        if vim.fn.strdisplaywidth(item.label) > 22 then
          marquee_rows[workspace_line] = { prefix = workspace_prefix, label = item.label, width = 22,
            style = styles[workspace_line] }
        end
        if editor_exists then
          local editor_line = #lines + 1
          rows[editor_line] = { kind = 'editor', item = item, git = group.git, name = group.name }
          lines[editor_line] = string.format('      %s Editor', editor_alive and '○' or '×')
          styles[editor_line] = editor_alive and 'WorkspacePocMuted' or 'WorkspacePocError'
        end
        for _, agent in ipairs(item.agent_states) do
          local agent_line = #lines + 1
          rows[agent_line] = { kind = 'agent', item = item, agent_id = agent.id }
          local label = type(agent.name) == 'string' and agent.name or '#' .. agent.id:sub(-4)
          local agent_prefix = '     ' .. agent_symbol .. ' ' .. agent.provider .. ': '
          local label_width = math.max(1, 28 - vim.fn.strdisplaywidth(agent_prefix))
          lines[agent_line] = agent_prefix .. marquee_text(label, label_width, marquee_tick)
          agent_markers[agent_line] = status_highlight(agent.status)
          if vim.fn.strdisplaywidth(label) > label_width then
            marquee_rows[agent_line] = { prefix = agent_prefix, label = label, width = label_width,
              marker_style = agent_markers[agent_line] }
          end
          local children_by_parent = {}
          local child_ids = {}
          for _, child in ipairs(agent.children) do child_ids[child.id] = true end
          for _, child in ipairs(agent.children) do
            local parent_id = child.parent_id and child_ids[child.parent_id] and child.parent_id or ''
            children_by_parent[parent_id] = children_by_parent[parent_id] or {}
            table.insert(children_by_parent[parent_id], child)
          end
          local visited = {}
          local function draw_children(parent_id, prefix, depth)
            if depth > 8 then return end
            local siblings = children_by_parent[parent_id] or {}
            for index, child in ipairs(siblings) do
              if not visited[child.id] then
                visited[child.id] = true
                local branch = index == #siblings and '└' or '├'
                local child_line = #lines + 1
                rows[child_line] = { kind = 'subagent', item = item, agent_id = agent.id }
                lines[child_line] = fit(string.format('       %s%s %s %s #%s', prefix, branch,
                  agent_symbol, child.label, child.id:sub(-4)), 28)
                agent_markers[child_line] = status_highlight(child.status)
                draw_children(child.id, prefix .. (index == #siblings and '  ' or '│ '), depth + 1)
              end
            end
          end
          draw_children('', '', 1)
        end
      end
    end
    lines[#lines + 1] = ''
  end
  if #found == 0 then
    lines[#lines + 1] = '  No workspaces yet'
    styles[#lines] = 'WorkspacePocMuted'
  else
    lines[#lines + 1] = fit(string.format('  %d projects · %d spaces', #ordered, #found), 28)
    styles[#lines] = 'WorkspacePocHint'
    if total_agents > 0 then
      lines[#lines + 1] = fit(string.format('  %d agents  ◉%d  !%d',
        total_agents, working_agents, attention_agents), 28)
      styles[#lines] = attention_agents > 0 and 'WorkspacePocAttention' or 'WorkspacePocHint'
    end
  end
  vim.bo[sidebar_buf].modifiable = true
  vim.api.nvim_buf_set_lines(sidebar_buf, 0, -1, false, lines)
  vim.bo[sidebar_buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(sidebar_buf, sidebar_ns, 0, -1)
  for line, group in pairs(styles) do
    vim.api.nvim_buf_set_extmark(sidebar_buf, sidebar_ns, line - 1, 0,
      { end_col = #lines[line], hl_group = group })
  end
  for line, group in pairs(agent_markers) do
    local column = assert(lines[line]:find(agent_symbol, 1, true)) - 1
    vim.api.nvim_buf_set_extmark(sidebar_buf, sidebar_ns, line - 1, column,
      { end_col = column + #agent_symbol, hl_group = group })
  end
  remember_windows()
end

local function focus_viewport()
  if not viewport_win or not vim.api.nvim_win_is_valid(viewport_win) then return end
  vim.api.nvim_set_current_win(viewport_win)
  if viewport_buf and vim.api.nvim_buf_is_valid(viewport_buf) and vim.bo[viewport_buf].buftype == 'terminal' then
    vim.cmd.startinsert()
  end
end

M.focus_viewport = focus_viewport

function M.toggle_sidebar()
  if not sidebar_win or not vim.api.nvim_win_is_valid(sidebar_win) then return end
  sidebar_collapsed = not sidebar_collapsed
  vim.api.nvim_win_set_width(sidebar_win, sidebar_collapsed and 3 or 28)
  refresh()
  if sidebar_collapsed and vim.api.nvim_get_current_win() == sidebar_win then focus_viewport() end
end

local function detach_viewport()
  if viewport_job then
    pcall(vim.fn.jobstop, viewport_job)
    vim.fn.jobwait({ viewport_job }, 1000)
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

local function child_command(socket)
  local child_init = vim.fn.fnamemodify(vim.env.NVIM_WORKSPACE_CHILD_INIT or
    vim.fs.joinpath(config_dir, 'init.lua'), ':p')
  assert(uv.fs_stat(child_init), 'child init.lua does not exist: ' .. child_init)
  local child_config_dir = vim.fs.dirname(child_init)
  local bootstrap = 'lua vim.opt.rtp:prepend(' .. vim.json.encode(child_config_dir) .. ')'
  return table.concat({
    'env -u NVIM', 'NVIM_ROLE=child', vim.fn.shellescape(vim.v.progpath),
    '--cmd', vim.fn.shellescape(bootstrap), '-u', vim.fn.shellescape(child_init),
    '--listen', vim.fn.shellescape(socket),
  }, ' ')
end

local function prepare_child_socket(socket)
  if not uv.fs_stat(socket) then return end
  assert(not socket_alive(socket), 'child RPC socket is still active: ' .. socket)
  assert(uv.fs_unlink(socket), 'cannot remove stale RPC socket: ' .. socket)
end

local function ensure_editor(item)
  if agents.has_editor(item) then return agents.editor(item) end
  local stat = uv.fs_stat(item.path)
  assert(stat and stat.type == 'directory',
    'workspace directory no longer exists: ' .. item.path)
  ensure_socket_dir()
  prepare_child_socket(item.socket)
  local result = tmux { 'new-window', '-d', '-t', item.name, '-n', 'editor', '-c', item.path,
    child_command(item.socket) }
  assert(result.code == 0, result.stderr)
  agents.editor(item)
  assert(vim.wait(3000, function() return socket_alive(item.socket) end, 50),
    'editor started but its RPC socket is not ready: ' .. item.socket)
end

local function switch(item, target)
  if not item then return end
  if not viewport_win or not vim.api.nvim_win_is_valid(viewport_win) then return end
  if target == 'editor' then
    ensure_editor(item)
  elseif target then
    agents.attach(item, target)
  end
  if active_id == item.id and viewport_buf and vim.api.nvim_buf_is_valid(viewport_buf)
    and viewport_job and vim.fn.jobwait({ viewport_job }, 0)[1] == -1 then
    focus_viewport()
    refresh()
    return
  end
  detach_viewport()
  active_id = item.id
  vim.api.nvim_set_current_win(viewport_win)
  viewport_buf = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_win_set_buf(viewport_win, viewport_buf)
  local attached_buf = viewport_buf
  -- The parent may itself run inside tmux. Clear its client marker for this attachment.
  local ok, job = pcall(vim.fn.termopen,
    { 'env', '-u', 'TMUX', 'tmux', '-L', socket_name, 'attach-session', '-t', item.name }, {
      on_exit = function()
        vim.schedule(function()
          if active_id == item.id and viewport_buf == attached_buf then
            active_id = nil
            refresh()
          end
        end)
      end,
    })
  if not ok or job <= 0 then
    active_id = nil
    detach_viewport()
    refresh()
    error(ok and 'failed to attach workspace terminal' or job)
  end
  viewport_job = job
  vim.keymap.set('t', '<C-g><C-g>', function()
    vim.cmd.stopinsert()
    if sidebar_win and vim.api.nvim_win_is_valid(sidebar_win) then vim.api.nvim_set_current_win(sidebar_win) end
  end, { buffer = viewport_buf, desc = 'Focus workspace sidebar' })
  vim.keymap.set('t', ':', function()
    vim.cmd.stopinsert()
    if sidebar_win and vim.api.nvim_win_is_valid(sidebar_win) then
      vim.api.nvim_set_current_win(sidebar_win)
      vim.api.nvim_feedkeys(':', 'n', false)
    end
  end, { buffer = viewport_buf, desc = 'Open parent command line' })
  vim.keymap.set('t', '<C-g>:', ':', { buffer = viewport_buf, desc = 'Send literal colon to child' })
  focus_viewport()
  refresh()
end

local function activate_row(line)
  local row = rows[line]
  if not row then return end
  if row.kind == 'toggle' then
    M.toggle_sidebar()
  elseif row.kind == 'project' then
    collapsed[row.key] = not collapsed[row.key]
    refresh()
  else
    local target = (row.kind == 'agent' or row.kind == 'subagent') and row.agent_id or 'editor'
    local ok, err = pcall(switch, row.item, target)
    if not ok then vim.notify(err, vim.log.levels.ERROR) end
  end
end

local function selected_workspace()
  local row = rows[vim.api.nvim_win_get_cursor(sidebar_win)[1]]
  return row and (row.item or row.source) or nil
end

local function open_agent(name)
  local item = selected_workspace()
  if not item then return vim.notify('Select a workspace or project', vim.log.levels.WARN) end
  local function start(provider, session_name)
    if not provider then return end
    local ok, err = pcall(function()
      agents.start(item, provider, session_name)
      switch(item)
    end)
    if not ok then return vim.notify(err, vim.log.levels.ERROR) end
  end
  local function prompt_name(provider)
    if not provider then return end
    if not vim.tbl_contains(agents.available(), provider) then
      return vim.notify('Unknown agent provider: ' .. provider, vim.log.levels.ERROR)
    end
    snacks.input({ prompt = 'Agent session name:', default = agents.default_name(item, provider) }, function(value)
      if value ~= nil then start(provider, value) end
    end)
  end
  if name then return prompt_name(name) end
  local available = agents.available()
  snacks.picker.select(available, { prompt = 'Agent provider:' }, prompt_name)
end

M.register_agent_provider = agents.register
M.agent_status = agents.list

local function add(path)
  ensure_socket_dir()
  local id, real, name, socket = identity(path)
  local existing = tmux { 'has-session', '-t', name }
  if existing.code == 0 then
    for _, item in ipairs(sessions()) do
      if item.id == id then switch(item, 'editor'); return end
    end
    error('existing tmux session lacks matching workspace metadata: ' .. name)
  end
  prepare_child_socket(socket)
  local result = tmux { 'new-session', '-d', '-s', name, '-c', real, '-n', 'editor', child_command(socket) }
  assert(result.code == 0, result.stderr)
  result = tmux { 'set-option', '-t', name, '@workspace_path', real }
  assert(result.code == 0, result.stderr)
  refresh()
  for _, item in ipairs(sessions()) do
    if item.id == id then switch(item, 'editor'); return end
  end
end

local function branch_check(source, branch, new_branch)
  assert(branch ~= '', 'branch name is required')
  local valid = vim.system({ 'git', 'check-ref-format', '--branch', branch }, { text = true }):wait(5000)
  assert(valid.code == 0, 'invalid branch name: ' .. branch)
  local exists = vim.system({ 'git', '-C', source, 'show-ref', '--quiet', '--verify', 'refs/heads/' .. branch },
    { text = true }):wait(5000)
  if new_branch then
    assert(exists.code ~= 0, 'branch already exists: ' .. branch)
  else
    assert(exists.code == 0, 'local branch does not exist: ' .. branch)
  end
end

local function default_worktree_path(source, project_name, branch)
  local suffix = branch:gsub('[^%w%._%-]+', '-')
  if suffix == '' then suffix = vim.fn.sha256(branch):sub(1, 8) end
  return vim.fs.joinpath(vim.fn.fnamemodify(source, ':h'), project_name .. '-' .. suffix)
end

function M.create_worktree(source_path, branch, target_path, opts)
  opts = opts or {}
  local source = assert(uv.fs_realpath(source_path), 'source workspace does not exist')
  local _, _, _, is_git = project_for(source)
  assert(is_git, 'select a Git project or workspace')
  branch = vim.trim(branch or '')
  branch_check(source, branch, opts.new_branch == true)
  assert(target_path and target_path ~= '', 'worktree path is required')
  local target = vim.fn.fnamemodify(vim.fn.expand(target_path), ':p'):gsub('/+$', '')
  assert(target ~= '' and not uv.fs_lstat(target), 'worktree path already exists: ' .. target)
  local parent = uv.fs_stat(vim.fn.fnamemodify(target, ':h'))
  assert(parent and parent.type == 'directory', 'worktree parent directory does not exist')
  local args = { 'git', '-C', source, 'worktree', 'add' }
  if opts.new_branch then
    vim.list_extend(args, { '-b', branch, target, 'HEAD' })
  else
    vim.list_extend(args, { target, branch })
  end
  local result = vim.system(args, { text = true }):wait()
  assert(result.code == 0, vim.trim(result.stderr))
  local ok, err = pcall(add, target)
  if not ok then error('worktree created at ' .. target .. ', but child launch failed: ' .. tostring(err)) end
  return target
end

local function prompt_worktree()
  local row = rows[vim.api.nvim_win_get_cursor(sidebar_win)[1]]
  if not row then return vim.notify('Select a project or workspace', vim.log.levels.WARN) end
  if not row.git then return vim.notify('Worktrees require a Git project', vim.log.levels.WARN) end
  local source = row.source or row.item
  vim.ui.select({ 'New branch from ' .. source.label, 'Existing local branch' },
    { prompt = 'Create worktree:' }, function(choice, index)
      if not choice then return end
      local new_branch = index == 1
      vim.ui.input({ prompt = 'Branch name: ' }, function(branch)
        if not branch or branch == '' then return end
        branch = vim.trim(branch)
        local ok, err = pcall(branch_check, source.path, branch, new_branch)
        if not ok then return vim.notify(err, vim.log.levels.ERROR) end
        vim.ui.input({ prompt = 'Worktree path: ', default = default_worktree_path(source.path, row.name, branch) },
          function(path)
            if not path or path == '' then return end
            local created, result = pcall(M.create_worktree, source.path, branch, path, { new_branch = new_branch })
            if not created then vim.notify(result, vim.log.levels.ERROR) end
          end)
      end)
    end)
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

local function send_child_command(command)
  local item
  for _, found in ipairs(sessions()) do
    if found.id == active_id then item = found; break end
  end
  if not item then return vim.notify('No active child workspace', vim.log.levels.WARN) end
  local selected, select_err = pcall(ensure_editor, item)
  if not selected then return vim.notify(select_err, vim.log.levels.ERROR) end
  local ok, channel = pcall(vim.fn.sockconnect, 'pipe', item.socket, { rpc = true })
  if not ok or channel <= 0 then return vim.notify('Child RPC socket unavailable', vim.log.levels.ERROR) end
  local success, err = pcall(vim.rpcrequest, channel, 'nvim_exec_lua', [[
    local command = ...
    vim.schedule(function()
      local ok, result = pcall(vim.cmd, command)
      if not ok then vim.notify('Child command failed: ' .. tostring(result), vim.log.levels.ERROR) end
    end)
  ]], { command })
  vim.fn.chanclose(channel)
  if not success then vim.notify('Child RPC failed: ' .. tostring(err), vim.log.levels.ERROR) end
end

function M.setup()
  assert(vim.fn.executable('tmux') == 1, 'workspace proof of concept requires tmux')
  setup_highlights()
  setup_snacks()
  ensure_socket_dir()
  agents.setup { socket_dir = socket_dir, tmux = tmux, on_change = refresh }
  vim.o.number = false
  vim.o.laststatus = 2
  vim.o.mouse = 'a'
  sidebar_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(sidebar_buf, 'workspace-poc://sidebar')
  vim.bo[sidebar_buf].buftype = 'nofile'
  vim.bo[sidebar_buf].bufhidden = 'hide'
  vim.api.nvim_win_set_buf(0, sidebar_buf)
  sidebar_win = vim.api.nvim_get_current_win()
  vim.cmd('rightbelow vsplit')
  viewport_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(viewport_win, vim.api.nvim_create_buf(false, true))
  vim.api.nvim_win_set_width(sidebar_win, 28)
  vim.wo[sidebar_win].winfixwidth = true
  vim.wo[sidebar_win].number = false
  vim.wo[sidebar_win].signcolumn = 'no'
  vim.wo[sidebar_win].wrap = false
  vim.wo[sidebar_win].cursorline = true
  vim.wo[sidebar_win].fillchars = 'eob: '
  vim.api.nvim_set_current_win(sidebar_win)
  vim.keymap.set('n', '<CR>', function() activate_row(vim.api.nvim_win_get_cursor(0)[1]) end,
    { buffer = sidebar_buf, desc = 'Open project or attach workspace' })
  vim.keymap.set('c', '<CR>', function()
    if vim.fn.getcmdtype() ~= ':' then return '<CR>' end
    local command_line = vim.fn.getcmdline()
    if command_line:sub(1, 1) ~= ':' then return '<CR>' end
    local command = command_line:sub(2)
    vim.schedule(function()
      if vim.trim(command) == '' then
        vim.notify('Type a child command after ::', vim.log.levels.WARN)
      else
        send_child_command(command)
      end
    end)
    return '<C-c>'
  end, { expr = true, desc = 'Send ::command to active child' })
  vim.keymap.set({ 'n', 't' }, '<LeftMouse>', function()
    local mouse = vim.fn.getmousepos()
    if mouse.winid == sidebar_win then
      vim.schedule(function()
        if not vim.api.nvim_win_is_valid(sidebar_win) then return end
        vim.cmd.stopinsert()
        vim.api.nvim_set_current_win(sidebar_win)
        if mouse.line > 0 and mouse.line <= vim.api.nvim_buf_line_count(sidebar_buf) then
          vim.api.nvim_win_set_cursor(sidebar_win, { mouse.line, 0 })
          activate_row(mouse.line)
        end
      end)
      return ''
    end
    if mouse.winid == viewport_win and viewport_buf then vim.schedule(focus_viewport) end
    return '<LeftMouse>'
  end, { expr = true, desc = 'Click project or workspace' })
  vim.keymap.set({ 'n', 't' }, '<C-g><C-b>', M.toggle_sidebar, { desc = 'Fold workspace sidebar' })
  vim.keymap.set('n', 'a', function()
    vim.ui.input({ prompt = 'Workspace directory: ', default = vim.fn.getcwd() }, function(path)
      if path and path ~= '' then
        local ok, err = pcall(add, path)
        if not ok then vim.notify(err, vim.log.levels.ERROR) end
      end
    end)
  end, { buffer = sidebar_buf, desc = 'Add workspace' })
  vim.keymap.set('n', 'w', prompt_worktree, { buffer = sidebar_buf, desc = 'Create Git worktree' })
  vim.keymap.set('n', 'b', M.toggle_sidebar, { buffer = sidebar_buf, desc = 'Fold workspace sidebar' })
  vim.keymap.set('n', 'r', refresh, { buffer = sidebar_buf, desc = 'Refresh workspaces' })
  vim.keymap.set('n', 'A', function() open_agent() end, { buffer = sidebar_buf, desc = 'Start or attach agent' })
  vim.keymap.set('n', 'e', function()
    local item = selected_workspace()
    if not item then return end
    local ok, err = pcall(switch, item, 'editor')
    if not ok then vim.notify(err, vim.log.levels.ERROR) end
  end, { buffer = sidebar_buf, desc = 'Focus child editor' })
  vim.api.nvim_create_user_command('WorkspacePocAdd', function(opts) add(opts.args) end,
    { nargs = 1, complete = 'dir' })
  vim.api.nvim_create_user_command('WorkspacePocRefresh', refresh, {})
  vim.api.nvim_create_user_command('WorkspacePocStatus', status, {})
  vim.api.nvim_create_user_command('WorkspacePocAgent', function(opts) open_agent(opts.args ~= '' and opts.args or nil) end,
    { nargs = '?', complete = function() return agents.available() end })
  vim.api.nvim_create_autocmd('VimResized', { callback = function() refresh() end })
  vim.api.nvim_create_autocmd('VimLeavePre', { callback = function()
    if window_poller then window_poller:stop(); window_poller:close(); window_poller = nil end
    if marquee_timer then marquee_timer:stop(); marquee_timer:close(); marquee_timer = nil end
    agents.close()
    detach_viewport()
  end })
  refresh()
  watch_windows()
  marquee_timer = uv.new_timer()
  marquee_timer:start(400, 400, function() vim.schedule(animate_sidebar) end)
end

return M
